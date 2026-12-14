CREATE OR ALTER PROCEDURE [OP].[spChangeGame]
    @Json NVARCHAR(MAX),
    @UserID BIGINT,
    @EventID BIGINT = NULL,
    @Action NVARCHAR(100) = NULL,
    @ServerElapsedMs INT = NULL,
    @ServerCorrectFlg BIT = NULL,
    @ServerRatio DECIMAL(5,4) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET QUOTED_IDENTIFIER ON;

    BEGIN TRY
        DECLARE @Now DATETIMEOFFSET = TODATETIMEOFFSET(SYSUTCDATETIME(), 0);
        DECLARE @NowUtc DATETIME2 = SYSUTCDATETIME();
        IF @EventID IS NULL SET @EventID = JSON_VALUE(@Json, '$.EventID');
        IF @Action IS NULL SET @Action = JSON_VALUE(@Json, '$.Action');

        IF @EventID IS NULL OR @Action IS NULL
        BEGIN
            THROW 50010, N'EventID vagy Action hiányzik a JSON-ből.', 1;
        END

        DECLARE @IsQM BIT = 0;
        DECLARE @IsOrg BIT = 0;
        DECLARE @CallerEventUserID BIGINT = NULL;
        IF @UserID IS NOT NULL
        BEGIN
            SELECT
                @IsOrg = CAST(MAX(CASE WHEN r.RoleTypeID = 1 THEN 1 ELSE 0 END) AS BIT),
                @IsQM = CAST(MAX(CASE WHEN r.id = 7 OR r.RoleTypeID = 2 THEN 1 ELSE 0 END) AS BIT),
                @CallerEventUserID = MAX(eu.id)
            FROM [EJ].[tblEventUser] eu
            LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
            LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
            WHERE eu.EventID = @EventID AND eu.UserID = @UserID AND eu.ActiveFlg = 1;

            SET @IsOrg = ISNULL(@IsOrg, 0);
            SET @IsQM = ISNULL(@IsQM, 0);
        END

        IF @Action NOT IN (N'Op.SubmitAnswer', N'Op.JoinTeam', N'Op.LeaveTeam', N'Op.React', N'Op.MosaicBuzz')
        BEGIN
            IF @IsQM = 0 AND @IsOrg = 0
            BEGIN
                THROW 50030, N'Nincs megfelelő jogosultságod!', 1;
            END
        END

        DECLARE @CurrentStateVersion BIGINT;
        SELECT @CurrentStateVersion = ISNULL(StateVersion, 0) FROM [OP].[tblEventSettings] WHERE EventID = @EventID;
        IF @CurrentStateVersion IS NULL SET @CurrentStateVersion = 0;

        DECLARE @NextStateVersion BIGINT = @CurrentStateVersion + 1;
        DECLARE @BlobBaseUrl NVARCHAR(200) = N'https://eventjoyteststorage.blob.core.windows.net/op-media/' + CAST(@EventID AS NVARCHAR(20)) + N'/';

        DECLARE @SignalRTargets TABLE (TargetGroup NVARCHAR(100), EventName NVARCHAR(50), CustomPayload NVARCHAR(MAX));
        DECLARE @DisconnectConns TABLE (ConnectionId NVARCHAR(128), RoleGroup NVARCHAR(32));
        DECLARE @OutPing NVARCHAR(MAX) = NULL;
        DECLARE @CardEQID INT = NULL;
        DECLARE @ReturnDesc NVARCHAR(400) = N'Sikeres művelet';
        DECLARE @ResultJson NVARCHAR(MAX) = NULL;

        BEGIN TRANSACTION;

        IF @Action = N'Op.SetPlayerFace'
        BEGIN
            DECLARE @PF_Face NVARCHAR(50) = ISNULL(JSON_VALUE(@Json, '$.Payload.Face'), '');
            UPDATE [OP].[tblEventSettings]
            SET PlayerFace = @PF_Face, UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @PF_Face AS Face,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @PF_Face AS Face, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.SetCurrent'
        BEGIN
            DECLARE @Current BIT = JSON_VALUE(@Json, '$.Payload.Current');
            IF @Current = 1
            BEGIN
                UPDATE [OP].[tblEventSettings] SET CurrentFlg = 0;
                UPDATE [OP].[tblEventSettings] SET CurrentFlg = 1, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            END
            ELSE
            BEGIN
                UPDATE [OP].[tblEventSettings] SET CurrentFlg = 0, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            END

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @Current AS [Current],
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @Current AS [Current], @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.ShowLobby'
        BEGIN
            DECLARE @LobbyTeamsJson NVARCHAR(MAX) = COALESCE(
                JSON_QUERY(@Json, '$.Payload.Teams'),
                JSON_QUERY(@Json, '$.Payload.teams')
            );
            IF @LobbyTeamsJson IS NULL
            BEGIN
                SET @LobbyTeamsJson = ISNULL((
                    SELECT
                        t.id AS TeamID,
                        t.id AS id,
                        t.KabalaID,
                        k.Name,
                        (SELECT COUNT(*) FROM [OP].[tblTeamMember] tmC WHERE tmC.TeamID = t.id AND tmC.ActiveFlg = 1) AS MemberCount,
                        ISNULL((
                            SELECT
                                tm.EventUserID,
                                u.Nickname,
                                CAST(CASE WHEN tm.LastSeenUtc IS NOT NULL AND tm.LastSeenUtc >= DATEADD(MINUTE, -3, @NowUtc) THEN 1 ELSE 0 END AS BIT) AS Online
                            FROM [OP].[tblTeamMember] tm
                            JOIN [EJ].[tblEventUser] eu ON tm.EventUserID = eu.id
                            JOIN [EJ].[tblUser] u ON eu.UserID = u.id
                            WHERE tm.TeamID = t.id AND tm.ActiveFlg = 1
                            FOR JSON PATH
                        ), '[]') AS Members
                    FROM [OP].[tblTeam] t
                    JOIN [OP].[tblKabala] k ON t.KabalaID = k.id
                    WHERE t.EventID = @EventID AND t.ActiveFlg = 1
                    FOR JSON PATH
                ), '[]');
            END

            DECLARE @LobbyNextRawJson NVARCHAR(MAX) = COALESCE(
                JSON_QUERY(@Json, '$.Payload.Next'),
                JSON_QUERY(@Json, '$.Payload.next'),
                JSON_QUERY(@Json, '$.Next'),
                JSON_QUERY(@Json, '$.next')
            );
            DECLARE @LobbyNextJson NVARCHAR(MAX) = NULL;
            IF @LobbyNextRawJson IS NOT NULL
            BEGIN
                DECLARE @LN_No INT = COALESCE(
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@LobbyNextRawJson, '$.No'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@LobbyNextRawJson, '$.no'))), N'') AS INT)
                );
                DECLARE @LN_Total INT = COALESCE(
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@LobbyNextRawJson, '$.Total'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@LobbyNextRawJson, '$.total'))), N'') AS INT)
                );
                DECLARE @LN_TypeCode NVARCHAR(32) = NULLIF(LTRIM(RTRIM(COALESCE(
                    JSON_VALUE(@LobbyNextRawJson, '$.TypeCode'),
                    JSON_VALUE(@LobbyNextRawJson, '$.typeCode'),
                    JSON_VALUE(@LobbyNextRawJson, '$.Type'),
                    JSON_VALUE(@LobbyNextRawJson, '$.type')
                ))), N'');

                IF @LN_No IS NOT NULL OR @LN_Total IS NOT NULL OR @LN_TypeCode IS NOT NULL
                BEGIN
                    SET @LobbyNextJson = (
                        SELECT
                            @LN_No AS No,
                            @LN_Total AS Total,
                            @LN_TypeCode AS TypeCode
                        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                    );
                END
            END

            DECLARE @LobbyScreenJson NVARCHAR(MAX) = (
                SELECT
                    'lobby' AS Screen,
                    'lobby' AS Face,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@LobbyTeamsJson) AS Teams,
                    JSON_QUERY(@LobbyNextJson) AS Next
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            UPDATE [OP].[tblEventSettings]
            SET Screen = 'lobby', ScreenJson = @LobbyScreenJson, UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
                UPDATE [OP].[DisplayCast] SET Face = 'lobby', PayloadJson = @LobbyScreenJson, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            ELSE
                INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, 'lobby', @LobbyScreenJson, @NextStateVersion, @Now);

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    'lobby' AS Screen,
                    'lobby' AS Face,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@LobbyTeamsJson) AS Teams,
                    JSON_QUERY(@LobbyNextJson) AS Next,
                    JSON_QUERY(@LobbyScreenJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.ShowTopics'
        BEGIN
            DECLARE @ST_Kind NVARCHAR(32) = ISNULL(NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.Kind'),
                JSON_VALUE(@Json, '$.Payload.kind')
            ))), N''), N'quiz');
            DECLARE @ST_TopicsJson NVARCHAR(MAX) = COALESCE(
                JSON_QUERY(@Json, '$.Payload.Topics'),
                JSON_QUERY(@Json, '$.Payload.topics')
            );
            IF @ST_TopicsJson IS NULL
            BEGIN
                SET @ST_TopicsJson = ISNULL((
                    SELECT
                        r.id AS RoundID,
                        r.TopicID,
                        COALESCE(topR.Name, rt.Name, N'') AS Title,
                        COALESCE(topR.Name, rt.Name, N'') AS Name,
                        rs.Code AS StatusCode,
                        r.SortIndex,
                        r.TipEnabled
                    FROM [OP].[tblRound] r
                    JOIN [OP].[tblRoundStatus] rs ON r.RoundStatusID = rs.id
                    JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                    LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
                    WHERE r.EventID = @EventID AND r.ActiveFlg = 1
                    ORDER BY r.SortIndex ASC
                    FOR JSON PATH
                ), '[]');
            END

            DECLARE @TopicsScreenJson NVARCHAR(MAX) = (
                SELECT
                    'topics' AS Screen,
                    'topics' AS Face,
                    @ST_Kind AS Kind,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@ST_TopicsJson) AS Topics
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            UPDATE [OP].[tblEventSettings]
            SET Screen = 'topics', ScreenJson = @TopicsScreenJson, UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
                UPDATE [OP].[DisplayCast] SET Face = 'topics', PayloadJson = @TopicsScreenJson, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            ELSE
                INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, 'topics', @TopicsScreenJson, @NextStateVersion, @Now);

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    'topics' AS Screen,
                    'topics' AS Face,
                    @ST_Kind AS Kind,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@ST_TopicsJson) AS Topics,
                    JSON_QUERY(@TopicsScreenJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.ShowDraw'
        BEGIN
            DECLARE @SD_Kind NVARCHAR(32) = ISNULL(NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.Kind'),
                JSON_VALUE(@Json, '$.Payload.kind')
            ))), N''), N'quiz');
            DECLARE @SD_TopicsJson NVARCHAR(MAX) = COALESCE(
                JSON_QUERY(@Json, '$.Payload.Topics'),
                JSON_QUERY(@Json, '$.Payload.topics')
            );
            DECLARE @SD_WinnerRoundID INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.WinnerRoundID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.WinnerRoundId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.winnerRoundId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.WinnerRoundID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.WinnerRoundId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.winnerRoundId'))), N'') AS INT)
            );
            DECLARE @SD_WinnerTitle NVARCHAR(200) = NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.WinnerTitle'),
                JSON_VALUE(@Json, '$.Payload.winnerTitle'),
                JSON_VALUE(@Json, '$.WinnerTitle'),
                JSON_VALUE(@Json, '$.winnerTitle')
            ))), N'');

            IF @SD_WinnerRoundID IS NULL AND @SD_WinnerTitle IS NULL
            BEGIN
                IF @SD_TopicsJson IS NULL OR LTRIM(RTRIM(@SD_TopicsJson)) = N'' OR LTRIM(RTRIM(@SD_TopicsJson)) = N'[]'
                BEGIN
                    SET @SD_TopicsJson = ISNULL((
                        SELECT
                            r.id AS RoundID,
                            r.TopicID,
                            COALESCE(topR.Name, rt.Name, N'') AS Title,
                            COALESCE(topR.Name, rt.Name, N'') AS Name,
                            rs.Code AS StatusCode,
                            r.SortIndex,
                            r.TipEnabled
                        FROM [OP].[tblRound] r
                        JOIN [OP].[tblRoundStatus] rs ON r.RoundStatusID = rs.id
                        JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                        LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
                        WHERE r.EventID = @EventID AND r.ActiveFlg = 1
                        ORDER BY r.SortIndex ASC
                        FOR JSON PATH
                    ), '[]');
                END

                IF @SD_TopicsJson IS NOT NULL AND ISJSON(@SD_TopicsJson) = 1
                BEGIN
                    SELECT TOP 1
                        @SD_WinnerRoundID = CASE
                            WHEN j.[type] = 5 THEN COALESCE(
                                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(j.value, '$.RoundID'))), N'') AS INT),
                                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(j.value, '$.RoundId'))), N'') AS INT),
                                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(j.value, '$.roundId'))), N'') AS INT),
                                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(j.value, '$.id'))), N'') AS INT),
                                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(j.value, '$.ID'))), N'') AS INT),
                                CASE
                                    WHEN JSON_VALUE(j.value, '$.id') LIKE N'round-%' THEN TRY_CAST(SUBSTRING(JSON_VALUE(j.value, '$.id'), 7, 20) AS INT)
                                    WHEN JSON_VALUE(j.value, '$.id') LIKE N'r-%' THEN TRY_CAST(SUBSTRING(JSON_VALUE(j.value, '$.id'), 3, 20) AS INT)
                                    WHEN JSON_VALUE(j.value, '$.id') LIKE N'r_%' THEN TRY_CAST(SUBSTRING(JSON_VALUE(j.value, '$.id'), 3, 20) AS INT)
                                    ELSE NULL
                                END
                            )
                            ELSE NULL
                        END,
                        @SD_WinnerTitle = NULLIF(LTRIM(RTRIM(CASE
                            WHEN j.[type] = 1 THEN j.value
                            WHEN j.[type] = 5 THEN COALESCE(
                                JSON_VALUE(j.value, '$.Title'),
                                JSON_VALUE(j.value, '$.title'),
                                JSON_VALUE(j.value, '$.Name'),
                                JSON_VALUE(j.value, '$.name'),
                                JSON_VALUE(j.value, '$.TopicName'),
                                JSON_VALUE(j.value, '$.topicName')
                            )
                            ELSE NULL
                        END)), N'')
                    FROM OPENJSON(@SD_TopicsJson) j
                    WHERE 1 = CASE
                        WHEN j.[type] = 1 AND NULLIF(LTRIM(RTRIM(j.value)), N'') IS NOT NULL THEN 1
                        WHEN j.[type] = 5 AND (
                            NULLIF(LTRIM(RTRIM(COALESCE(JSON_VALUE(j.value, '$.Title'), JSON_VALUE(j.value, '$.title'), JSON_VALUE(j.value, '$.Name'), JSON_VALUE(j.value, '$.name'), JSON_VALUE(j.value, '$.TopicName'), JSON_VALUE(j.value, '$.topicName')))), N'') IS NOT NULL
                            OR NULLIF(LTRIM(RTRIM(COALESCE(JSON_VALUE(j.value, '$.RoundID'), JSON_VALUE(j.value, '$.RoundId'), JSON_VALUE(j.value, '$.roundId'), JSON_VALUE(j.value, '$.id'), JSON_VALUE(j.value, '$.ID')))), N'') IS NOT NULL
                        ) THEN 1
                        ELSE 0
                    END
                    ORDER BY NEWID();
                END

                IF @SD_WinnerRoundID IS NULL AND @SD_WinnerTitle IS NOT NULL
                BEGIN
                    SELECT TOP 1 @SD_WinnerRoundID = r.id
                    FROM [OP].[tblRound] r
                    JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                    LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
                    WHERE r.EventID = @EventID
                      AND r.ActiveFlg = 1
                      AND COALESCE(topR.Name, rt.Name, N'') = @SD_WinnerTitle
                    ORDER BY r.SortIndex ASC, r.id ASC;
                END
                ELSE IF @SD_WinnerRoundID IS NOT NULL AND @SD_WinnerTitle IS NULL
                BEGIN
                    SELECT TOP 1 @SD_WinnerTitle = NULLIF(LTRIM(RTRIM(COALESCE(topR.Name, rt.Name, N''))), N'')
                    FROM [OP].[tblRound] r
                    JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                    LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
                    WHERE r.EventID = @EventID
                      AND r.ActiveFlg = 1
                      AND r.id = @SD_WinnerRoundID;
                END

                IF @SD_WinnerRoundID IS NULL AND @SD_WinnerTitle IS NULL
                BEGIN
                    SELECT TOP 1
                        @SD_WinnerRoundID = r.id,
                        @SD_WinnerTitle = NULLIF(LTRIM(RTRIM(COALESCE(topR.Name, rt.Name, N''))), N'')
                    FROM [OP].[tblRound] r
                    JOIN [OP].[tblRoundStatus] rs ON r.RoundStatusID = rs.id
                    JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                    LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
                    WHERE r.EventID = @EventID AND r.ActiveFlg = 1
                    ORDER BY
                        CASE WHEN rs.Code = 'pending' THEN 0 ELSE 1 END,
                        CASE
                            WHEN @SD_Kind = N'game' AND rt.Code != 'main_quiz' THEN 0
                            WHEN @SD_Kind != N'game' AND rt.Code = 'main_quiz' THEN 0
                            ELSE 1
                        END,
                        NEWID();
                END
            END

            IF @SD_TopicsJson IS NULL SET @SD_TopicsJson = '[]';

            DECLARE @DrawScreenJson NVARCHAR(MAX) = (
                SELECT
                    'draw' AS Screen,
                    'draw' AS Face,
                    @SD_Kind AS Kind,
                    @SD_WinnerRoundID AS WinnerRoundID,
                    @SD_WinnerTitle AS WinnerTitle,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@SD_TopicsJson) AS Topics
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            UPDATE [OP].[tblEventSettings]
            SET Screen = 'draw', ScreenJson = @DrawScreenJson, UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
                UPDATE [OP].[DisplayCast] SET Face = 'draw', PayloadJson = @DrawScreenJson, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            ELSE
                INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, 'draw', @DrawScreenJson, @NextStateVersion, @Now);

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    'draw' AS Screen,
                    'draw' AS Face,
                    @SD_Kind AS Kind,
                    @SD_WinnerRoundID AS WinnerRoundID,
                    @SD_WinnerTitle AS WinnerTitle,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@SD_TopicsJson) AS Topics,
                    JSON_QUERY(@DrawScreenJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.CastDisplay'
        BEGIN
            DECLARE @PayloadJsonObj NVARCHAR(MAX) = ISNULL(JSON_QUERY(@Json, '$.Payload'), @Json);
            DECLARE @Face NVARCHAR(50) = COALESCE(
                JSON_VALUE(@Json, '$.Payload.Face'),
                JSON_VALUE(@Json, '$.Payload.face'),
                JSON_VALUE(@PayloadJsonObj, '$.Face'),
                JSON_VALUE(@PayloadJsonObj, '$.face')
            );

            DECLARE @CD_RoundID INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.RoundID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.RoundId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.roundId'))), N'') AS INT)
            );
            DECLARE @CD_EventQuestionID INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.EventQuestionID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.EventQuestionId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.QuestionId'))), N'') AS INT)
            );
            DECLARE @CD_ClockPhase NVARCHAR(32) = COALESCE(JSON_VALUE(@PayloadJsonObj, '$.ClockPhase'), JSON_VALUE(@PayloadJsonObj, '$.clockPhase'));
            DECLARE @CD_ClockHold BIT = CAST(COALESCE(
                JSON_VALUE(@PayloadJsonObj, '$.ClockHold'),
                JSON_VALUE(@PayloadJsonObj, '$.clockHold'),
                JSON_VALUE(@PayloadJsonObj, '$.Hold'),
                JSON_VALUE(@PayloadJsonObj, '$.hold')
            ) AS BIT);
            DECLARE @CD_ClockLeftMs INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.ClockLeftMs'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.clockLeftMs'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.LeftMs'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.leftMs'))), N'') AS INT)
            );
            DECLARE @CD_ClockTotalMs INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.ClockTotalMs'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@PayloadJsonObj, '$.clockTotalMs'))), N'') AS INT)
            );
            DECLARE @CD_MosaicTipName NVARCHAR(100) = COALESCE(
                JSON_VALUE(@PayloadJsonObj, '$.MosaicTipName'),
                JSON_VALUE(@PayloadJsonObj, '$.mosaicTipName'),
                JSON_VALUE(@PayloadJsonObj, '$.TipName'),
                JSON_VALUE(@PayloadJsonObj, '$.tipName'),
                JSON_VALUE(@PayloadJsonObj, '$.Nickname'),
                JSON_VALUE(@PayloadJsonObj, '$.nickname')
            );
            DECLARE @CD_MosaicTipTeam NVARCHAR(100) = COALESCE(
                JSON_VALUE(@PayloadJsonObj, '$.MosaicTipTeam'),
                JSON_VALUE(@PayloadJsonObj, '$.mosaicTipTeam'),
                JSON_VALUE(@PayloadJsonObj, '$.TipTeam'),
                JSON_VALUE(@PayloadJsonObj, '$.tipTeam'),
                JSON_VALUE(@PayloadJsonObj, '$.TeamName'),
                JSON_VALUE(@PayloadJsonObj, '$.teamName')
            );
            DECLARE @CD_MosaicBlocked BIT = CAST(COALESCE(
                JSON_VALUE(@PayloadJsonObj, '$.MosaicBlocked'),
                JSON_VALUE(@PayloadJsonObj, '$.mosaicBlocked'),
                JSON_VALUE(@PayloadJsonObj, '$.Blocked'),
                JSON_VALUE(@PayloadJsonObj, '$.blocked')
            ) AS BIT);
            DECLARE @CD_MosaicOutTeamIdsRaw NVARCHAR(MAX) = COALESCE(
                JSON_QUERY(@PayloadJsonObj, '$.MosaicOutTeamIds'),
                JSON_QUERY(@PayloadJsonObj, '$.mosaicOutTeamIds'),
                JSON_VALUE(@PayloadJsonObj, '$.MosaicOutTeamIds'),
                JSON_VALUE(@PayloadJsonObj, '$.mosaicOutTeamIds')
            );
            DECLARE @CD_MosaicOutTeamIds NVARCHAR(MAX) = NULL;
            IF @CD_MosaicOutTeamIdsRaw IS NOT NULL
            BEGIN
                DECLARE @CD_TrimOut NVARCHAR(MAX) = LTRIM(RTRIM(@CD_MosaicOutTeamIdsRaw));
                IF LEFT(@CD_TrimOut, 1) = N'[' AND ISJSON(@CD_TrimOut) = 1
                BEGIN
                    SET @CD_MosaicOutTeamIds = @CD_TrimOut;
                END
                ELSE IF @CD_TrimOut = N''
                BEGIN
                    SET @CD_MosaicOutTeamIds = N'[]';
                END
                ELSE
                BEGIN
                    DECLARE @CD_ParsedOut NVARCHAR(MAX) = (
                        SELECT '[' + STRING_AGG(CAST(TRY_CAST(LTRIM(RTRIM(value)) AS INT) AS NVARCHAR(20)), ',') + ']'
                        FROM STRING_SPLIT(@CD_TrimOut, ',')
                        WHERE TRY_CAST(LTRIM(RTRIM(value)) AS INT) IS NOT NULL
                    );
                    SET @CD_MosaicOutTeamIds = ISNULL(@CD_ParsedOut, N'[]');
                END
            END

            IF ISJSON(@PayloadJsonObj) = 1
            BEGIN
                IF @CD_RoundID IS NOT NULL
                    SET @PayloadJsonObj = JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(@PayloadJsonObj, '$.RoundID', @CD_RoundID), '$.RoundId', NULL), '$.roundId', NULL);
                IF @CD_EventQuestionID IS NOT NULL
                    SET @PayloadJsonObj = JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(@PayloadJsonObj, '$.EventQuestionID', @CD_EventQuestionID), '$.EventQuestionId', NULL), '$.QuestionId', NULL);
                IF @CD_ClockLeftMs IS NOT NULL
                    SET @PayloadJsonObj = JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(@PayloadJsonObj, '$.ClockLeftMs', @CD_ClockLeftMs), '$.clockLeftMs', NULL), '$.LeftMs', NULL), '$.leftMs', NULL);
                IF @CD_MosaicTipName IS NOT NULL
                    SET @PayloadJsonObj = JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(@PayloadJsonObj, '$.MosaicTipName', @CD_MosaicTipName), '$.mosaicTipName', NULL), '$.TipName', NULL), '$.tipName', NULL), '$.Nickname', NULL), '$.nickname', NULL);
                IF @CD_MosaicTipTeam IS NOT NULL
                    SET @PayloadJsonObj = JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(JSON_MODIFY(@PayloadJsonObj, '$.MosaicTipTeam', @CD_MosaicTipTeam), '$.mosaicTipTeam', NULL), '$.TipTeam', NULL), '$.tipTeam', NULL), '$.TeamName', NULL), '$.teamName', NULL);
                IF @CD_MosaicOutTeamIds IS NOT NULL
                    SET @PayloadJsonObj = JSON_MODIFY(JSON_MODIFY(@PayloadJsonObj, '$.MosaicOutTeamIds', JSON_QUERY(@CD_MosaicOutTeamIds)), '$.mosaicOutTeamIds', NULL);
            END

            IF @CD_ClockLeftMs IS NOT NULL
            BEGIN
                UPDATE eq
                SET eq.ClockLeftMs = @CD_ClockLeftMs
                FROM [OP].[tblEventQuestion] eq
                JOIN [OP].[tblRound] r ON eq.RoundID = r.id
                JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                WHERE r.EventID = @EventID AND eq.StatusCode = 'active' AND eq.ActiveFlg = 1 AND rt.Code = 'manual_display';
            END

            IF @Face IN ('lobby', 'topics', 'draw', 'results', 'idle', 'join', 'interlude')
            BEGIN
                UPDATE [OP].[tblEventSettings]
                SET Screen = @Face, ScreenJson = @PayloadJsonObj, UpdatedAtUtc = @Now
                WHERE EventID = @EventID;
            END

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
            BEGIN
                UPDATE [OP].[DisplayCast] SET Face = @Face, PayloadJson = @PayloadJsonObj, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            END
            ELSE
            BEGIN
                INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, @Face, @PayloadJsonObj, @NextStateVersion, @Now);
            END

            DECLARE @CD_Screen NVARCHAR(50) = COALESCE(
                @Face,
                JSON_VALUE(@PayloadJsonObj, '$.Screen'),
                JSON_VALUE(@PayloadJsonObj, '$.screen')
            );
            DECLARE @CD_InnerPayload NVARCHAR(MAX) = CASE
                WHEN ISJSON(@PayloadJsonObj) = 1 AND LEFT(LTRIM(@PayloadJsonObj), 1) = N'{' THEN @PayloadJsonObj
                ELSE N'{}'
            END;
            SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.Payload', NULL);
            IF @CD_Screen IS NOT NULL
            BEGIN
                SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.Face', ISNULL(@Face, @CD_Screen));
                SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.Screen', @CD_Screen);
            END
            SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.StateVersion', @NextStateVersion);
            IF @CD_ClockPhase IS NOT NULL
                SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.ClockPhase', @CD_ClockPhase);
            IF @CD_ClockHold IS NOT NULL
            BEGIN
                SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.ClockHold', @CD_ClockHold);
                SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.Hold', @CD_ClockHold);
            END
            IF @CD_ClockTotalMs IS NOT NULL
                SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.ClockTotalMs', @CD_ClockTotalMs);
            IF @CD_MosaicBlocked IS NOT NULL
                SET @CD_InnerPayload = JSON_MODIFY(@CD_InnerPayload, '$.MosaicBlocked', @CD_MosaicBlocked);

            DECLARE @CD_OutPingObj NVARCHAR(MAX) = @CD_InnerPayload;
            SET @CD_OutPingObj = JSON_MODIFY(@CD_OutPingObj, '$.Action', @Action);
            SET @CD_OutPingObj = JSON_MODIFY(@CD_OutPingObj, '$.EventID', @EventID);
            SET @CD_OutPingObj = JSON_MODIFY(@CD_OutPingObj, '$.Payload', JSON_QUERY(@CD_InnerPayload));

            SET @OutPing = @CD_OutPingObj;
        END
        ELSE IF @Action = N'Op.ShowLeaderboard'
        BEGIN
            DECLARE @Board NVARCHAR(50) = ISNULL(NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.Board'),
                JSON_VALUE(@Json, '$.Payload.board')
            ))), N''), N'main');
            DECLARE @Lbd_RoundID INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.RoundID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.RoundId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.roundId'))), N'') AS INT)
            );
            DECLARE @Lbd_ExtraGameId NVARCHAR(100) = NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.ExtraGameId'),
                JSON_VALUE(@Json, '$.Payload.extraGameId'),
                JSON_VALUE(@Json, '$.Payload.ExtraGameID')
            ))), N'');
            DECLARE @Lbd_Title NVARCHAR(200) = NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.Title'),
                JSON_VALUE(@Json, '$.Payload.title'),
                JSON_VALUE(@Json, '$.Title'),
                JSON_VALUE(@Json, '$.title')
            ))), N'');
            DECLARE @Lbd_BoardKey NVARCHAR(100) = @Board
                + CASE WHEN @Lbd_RoundID IS NOT NULL THEN N':r' + CAST(@Lbd_RoundID AS NVARCHAR(20)) ELSE N'' END
                + CASE WHEN @Lbd_ExtraGameId IS NOT NULL THEN N':e' + LOWER(@Lbd_ExtraGameId) ELSE N'' END;

            CREATE TABLE #TempBoard (TeamID BIGINT, Name NVARCHAR(200), Points DECIMAL(12,4), PreviousPoints DECIMAL(12,4), Place BIGINT);
            INSERT INTO #TempBoard EXEC [OP].[spGetLeaderboard] @EventID = @EventID, @Board = @Board, @UserID = @UserID, @RoundID = @Lbd_RoundID, @ExtraGameId = @Lbd_ExtraGameId;

            MERGE INTO [OP].[tblDisplayBoard] AS target
            USING #TempBoard AS source
            ON target.EventID = @EventID AND target.Board = @Lbd_BoardKey AND target.TeamID = source.TeamID
            WHEN MATCHED AND target.DisplayedPoints != source.Points THEN
                UPDATE SET PreviousPoints = target.DisplayedPoints, DisplayedPoints = source.Points
            WHEN NOT MATCHED THEN
                INSERT (EventID, Board, TeamID, DisplayedPoints, PreviousPoints, ActiveFlg)
                VALUES (@EventID, @Lbd_BoardKey, source.TeamID, source.Points, 0, 1);

            DECLARE @Lbd_RowsJson NVARCHAR(MAX) = ISNULL((
                SELECT
                    tb.Name AS Name,
                    CASE
                        WHEN @Board = N'shadow' THEN ISNULL(shTeam.KabalaName, N'')
                        ELSE N''
                    END AS Team,
                    tb.Points AS Points,
                    ISNULL(db.PreviousPoints, tb.PreviousPoints) AS PreviousPoints,
                    tb.Place AS Place
                FROM #TempBoard tb
                LEFT JOIN [OP].[tblDisplayBoard] db
                    ON db.EventID = @EventID AND db.Board = @Lbd_BoardKey AND db.TeamID = tb.TeamID
                OUTER APPLY (
                    SELECT TOP 1 k.Name AS KabalaName
                    FROM [OP].[tblTeamMember] tm
                    JOIN [OP].[tblTeam] t ON t.id = tm.TeamID AND t.EventID = @EventID AND t.ActiveFlg = 1
                    JOIN [OP].[tblKabala] k ON k.id = t.KabalaID
                    WHERE @Board = N'shadow' AND tm.EventUserID = tb.TeamID AND tm.ActiveFlg = 1
                    ORDER BY tm.id DESC
                ) shTeam
                ORDER BY tb.Place ASC, tb.Points DESC, tb.Name ASC
                FOR JSON PATH
            ), N'[]');

            DROP TABLE #TempBoard;

            DECLARE @LbdScreenJson NVARCHAR(MAX) = (
                SELECT
                    'results' AS Screen,
                    'results' AS Face,
                    @Board AS Board,
                    @Lbd_RoundID AS RoundID,
                    @Lbd_ExtraGameId AS ExtraGameId,
                    @Lbd_Title AS Title,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@Lbd_RowsJson) AS Rows
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            UPDATE [OP].[tblEventSettings]
            SET Screen = 'results', ScreenJson = @LbdScreenJson, UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
                UPDATE [OP].[DisplayCast] SET Face = 'results', PayloadJson = @LbdScreenJson, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            ELSE
                INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, 'results', @LbdScreenJson, @NextStateVersion, @Now);

            SET @OutPing = (
                SELECT
                    @EventID AS EventID,
                    @Action AS Action,
                    'leaderboard' AS State,
                    'results' AS Screen,
                    'results' AS Face,
                    @Board AS Board,
                    @Lbd_RoundID AS RoundID,
                    @Lbd_ExtraGameId AS ExtraGameId,
                    @Lbd_Title AS Title,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@Lbd_RowsJson) AS Rows,
                    JSON_QUERY(@LbdScreenJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.ShowInterlude'
        BEGIN
            DECLARE @ILE_ReqKind NVARCHAR(32) = LOWER(LTRIM(RTRIM(ISNULL(JSON_VALUE(@Json, '$.Payload.Kind'), N''))));
            DECLARE @ILE_HasExtraIdParam BIT = CASE
                WHEN NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.ExtraQuestionID'))), N'') IS NOT NULL
                  OR NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.ExtraQuestionId'))), N'') IS NOT NULL
                  OR NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.ExtraQuestionID'))), N'') IS NOT NULL
                  OR NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.ExtraQuestionId'))), N'') IS NOT NULL
                THEN 1 ELSE 0
            END;
            DECLARE @ILE_IsExtraReq BIT = CASE WHEN @ILE_ReqKind = N'extra' OR @ILE_HasExtraIdParam = 1 THEN 1 ELSE 0 END;

            IF @ILE_IsExtraReq = 0
            BEGIN
                DECLARE @ILE_PeekEQID INT = COALESCE(
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionID'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionId'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionID'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionId'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.EventQuestionID'))), N'') AS INT)
                );

                IF @ILE_PeekEQID IS NOT NULL AND EXISTS (
                    SELECT 1
                    FROM [OP].[tblEventQuestion] eqP
                    JOIN [OP].[tblRound] rP ON eqP.RoundID = rP.id
                    JOIN [OP].[tblRoundType] rtP ON rP.RoundTypeID = rtP.id
                    WHERE eqP.id = @ILE_PeekEQID
                      AND eqP.EventID = @EventID
                      AND eqP.ActiveFlg = 1
                      AND LOWER(LTRIM(RTRIM(ISNULL(rtP.Code, N'')))) != N'main_quiz'
                )
                BEGIN
                    SET @ILE_IsExtraReq = 1;
                END
            END

            IF @ILE_IsExtraReq = 1
            BEGIN
                DECLARE @ILE_EventQuestionID INT = COALESCE(
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.ExtraQuestionID'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.ExtraQuestionId'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionID'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionId'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionID'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionId'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.ExtraQuestionID'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.ExtraQuestionId'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.EventQuestionID'))), N'') AS INT)
                );

                IF @ILE_EventQuestionID IS NULL
                BEGIN
                    SELECT TOP 1 @ILE_EventQuestionID = eq.id
                    FROM [OP].[tblEventQuestion] eq
                    JOIN [OP].[tblRound] r ON eq.RoundID = r.id
                    JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                    WHERE eq.EventID = @EventID
                      AND eq.ActiveFlg = 1
                      AND eq.StatusCode = 'stopped'
                      AND LOWER(LTRIM(RTRIM(ISNULL(rt.Code, N'')))) != N'main_quiz'
                    ORDER BY eq.StoppedAtUtc DESC, eq.id DESC;
                END

                IF @ILE_EventQuestionID IS NULL
                BEGIN
                    THROW 50041, N'Hiányzó vagy nem található ExtraQuestionID az interlude képernyőhöz.', 1;
                END

                DECLARE @ILE_QuestionID INT = NULL,
                        @ILE_RoundID INT = NULL,
                        @ILE_SortIndex INT = NULL,
                        @ILE_RoundQuestionCount INT = 0,
                        @ILE_TopicName NVARCHAR(200) = NULL,
                        @ILE_TypeCode NVARCHAR(32) = NULL,
                        @ILE_TypeLabel NVARCHAR(100) = NULL,
                        @ILE_RoundTypeCode NVARCHAR(50) = NULL,
                        @ILE_SyncFlg BIT = 0,
                        @ILE_Now_SubmittedTotal INT = 0,
                        @ILE_Now_CorrectTotal INT = 0,
                        @ILE_Now_ReactHeart INT = 0,
                        @ILE_Now_ReactLaugh INT = 0,
                        @ILE_Now_ReactFire INT = 0,
                        @ILE_Now_ReactSad INT = 0,
                        @ILE_Now_ReactPoop INT = 0,
                        @ILE_Now_FastestElapsedSec DECIMAL(8,3) = NULL,
                        @ILE_Now_FastestNickname NVARCHAR(200) = NULL,
                        @ILE_Now_FastestTeamName NVARCHAR(200) = NULL,
                        @ILE_Q_SubmittedTotal INT = 0,
                        @ILE_Q_CorrectTotal INT = 0,
                        @ILE_Q_ReactHeart INT = 0,
                        @ILE_Q_ReactLaugh INT = 0,
                        @ILE_Q_ReactFire INT = 0,
                        @ILE_Q_ReactSad INT = 0,
                        @ILE_Q_ReactPoop INT = 0,
                        @ILE_Q_FastestElapsedSec DECIMAL(8,3) = NULL,
                        @ILE_Q_FastestNickname NVARCHAR(200) = NULL,
                        @ILE_Q_FastestTeamName NVARCHAR(200) = NULL;

                SELECT
                    @ILE_QuestionID            = eq.QuestionID,
                    @ILE_RoundID               = eq.RoundID,
                    @ILE_SortIndex             = eq.SortIndex,
                    @ILE_TopicName             = COALESCE(
                        NULLIF(LTRIM(RTRIM(rt.Name)), N''),
                        NULLIF(LTRIM(RTRIM(topR.Name)), N''),
                        NULLIF(LTRIM(RTRIM(topQ.Name)), N''),
                        N''
                    ),
                    @ILE_TypeCode              = LOWER(LTRIM(RTRIM(qt.Code))),
                    @ILE_TypeLabel             = qt.Name,
                    @ILE_RoundTypeCode         = LOWER(LTRIM(RTRIM(rt.Code))),
                    @ILE_SyncFlg               = ISNULL(eq.SyncFlg, 0),
                    @ILE_Now_SubmittedTotal    = ISNULL(eq.SubmittedTotal, 0),
                    @ILE_Now_CorrectTotal      = ISNULL(eq.CorrectTotal, 0),
                    @ILE_Now_ReactHeart        = ISNULL(eq.ReactHeart, 0),
                    @ILE_Now_ReactLaugh        = ISNULL(eq.ReactLaugh, 0),
                    @ILE_Now_ReactFire         = ISNULL(eq.ReactFire, 0),
                    @ILE_Now_ReactSad          = ISNULL(eq.ReactSad, 0),
                    @ILE_Now_ReactPoop         = ISNULL(eq.ReactPoop, 0),
                    @ILE_Now_FastestElapsedSec = eq.FastestElapsedSec,
                    @ILE_Now_FastestNickname   = eq.FastestNickname,
                    @ILE_Now_FastestTeamName   = eq.FastestTeamName,
                    @ILE_Q_SubmittedTotal      = ISNULL(q.SubmittedTotal, 0),
                    @ILE_Q_CorrectTotal        = ISNULL(q.CorrectTotal, 0),
                    @ILE_Q_ReactHeart          = ISNULL(q.ReactHeart, 0),
                    @ILE_Q_ReactLaugh          = ISNULL(q.ReactLaugh, 0),
                    @ILE_Q_ReactFire           = ISNULL(q.ReactFire, 0),
                    @ILE_Q_ReactSad            = ISNULL(q.ReactSad, 0),
                    @ILE_Q_ReactPoop           = ISNULL(q.ReactPoop, 0),
                    @ILE_Q_FastestElapsedSec   = q.FastestElapsedSec,
                    @ILE_Q_FastestNickname     = q.FastestNickname,
                    @ILE_Q_FastestTeamName     = q.FastestTeamName
                FROM [OP].[tblEventQuestion] eq
                JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
                JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
                JOIN [OP].[tblRound] r ON eq.RoundID = r.id
                JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
                LEFT JOIN [OP].[tblTopic] topQ ON q.TopicID = topQ.id
                WHERE eq.id = @ILE_EventQuestionID
                  AND eq.EventID = @EventID
                  AND eq.ActiveFlg = 1
                  AND LOWER(LTRIM(RTRIM(ISNULL(rt.Code, N'')))) != N'main_quiz';

                IF @ILE_RoundID IS NULL
                BEGIN
                    THROW 50041, N'A megadott extra játék kérdés nem található ennél az eseménynél.', 1;
                END

                -- Opció nélküli (no_options) extra kérdésnél az interlude kimarad
                IF @ILE_TypeCode = N'no_options'
                BEGIN
                    COMMIT TRANSACTION;
                    SELECT 1 AS ReturnValue, N'Interlude kihagyva (opció nélküli kérdés).' AS ReturnDescription;
                    SELECT TargetGroup, EventName, CustomPayload AS PayloadJson FROM @SignalRTargets;
                    SELECT ConnectionId FROM @DisconnectConns;
                    RETURN;
                END

                SET @ILE_RoundQuestionCount = ISNULL((
                    SELECT COUNT(*)
                    FROM [OP].[tblEventQuestion]
                    WHERE RoundID = @ILE_RoundID AND EventID = @EventID AND ActiveFlg = 1
                ), 0);

                DECLARE @ILE_AnsweredCount INT = 0,
                        @ILE_CorrectCount INT = 0,
                        @ILE_RosterCount INT = 0,
                        @ILE_FastestEventUserID BIGINT = NULL,
                        @ILE_FastestNickname NVARCHAR(200) = NULL,
                        @ILE_FastestTeamName NVARCHAR(200) = NULL,
                        @ILE_FastestElapsedMs INT = NULL,
                        @ILE_GlobalAnsweredTotal INT = 0,
                        @ILE_GlobalCorrectTotal INT = 0,
                        @ILE_GlobalCorrectPct DECIMAL(5,2) = 0.00,
                        @ILE_NextEventQuestionID INT = NULL,
                        @ILE_NextTypeCode NVARCHAR(32) = NULL,
                        @ILE_NextTypeLabel NVARCHAR(100) = NULL,
                        @ILE_ReactionSummaryJson NVARCHAR(MAX) = NULL,
                        @ILE_ComputedAtUtc DATETIMEOFFSET = NULL,
                        @ILE_HasRecap BIT = 0;

                IF OBJECT_ID('[OP].[tblEventQuestionRecap]', 'U') IS NOT NULL
                BEGIN
                    SELECT
                        @ILE_AnsweredCount       = rec.AnsweredCount,
                        @ILE_CorrectCount        = rec.CorrectCount,
                        @ILE_RosterCount         = rec.RosterCount,
                        @ILE_FastestEventUserID  = rec.FastestEventUserID,
                        @ILE_FastestNickname     = rec.FastestNickname,
                        @ILE_FastestTeamName     = rec.FastestTeamName,
                        @ILE_FastestElapsedMs    = rec.FastestElapsedMs,
                        @ILE_GlobalAnsweredTotal = rec.GlobalAnsweredTotal,
                        @ILE_GlobalCorrectTotal  = rec.GlobalCorrectTotal,
                        @ILE_GlobalCorrectPct    = rec.GlobalCorrectPct,
                        @ILE_NextEventQuestionID = rec.NextEventQuestionID,
                        @ILE_NextTypeCode        = rec.NextTypeCode,
                        @ILE_NextTypeLabel       = rec.NextTypeLabel,
                        @ILE_ReactionSummaryJson = rec.ReactionSummaryJson,
                        @ILE_ComputedAtUtc       = rec.ComputedAtUtc,
                        @ILE_HasRecap            = 1
                    FROM [OP].[tblEventQuestionRecap] rec
                    WHERE rec.EventQuestionID = @ILE_EventQuestionID
                      AND rec.EventID = @EventID;
                END

                IF @ILE_HasRecap = 0
                BEGIN
                    SET @ILE_RosterCount = ISNULL((
                        SELECT COUNT(DISTINCT tm.EventUserID)
                        FROM [OP].[tblTeamMember] tm
                        JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
                        WHERE t.EventID = @EventID AND t.ActiveFlg = 1 AND tm.ActiveFlg = 1
                    ), 0);

                    ;WITH ExtraStoppedAnswerableQuestions AS (
                        SELECT eqG.id AS EventQuestionID
                        FROM [OP].[tblEventQuestion] eqG
                        JOIN [OP].[tblQuestion] qG ON eqG.QuestionID = qG.id
                        JOIN [OP].[tblQuestionType] qtG ON qG.QuestionTypeID = qtG.id
                        WHERE eqG.EventID = @EventID
                          AND eqG.ActiveFlg = 1
                          AND eqG.StatusCode = 'stopped'
                          AND qtG.Code != 'no_options'
                    ),
                    ExtraLatestEventAnswers AS (
                        SELECT
                            aG.EventQuestionID,
                            aG.EventUserID,
                            ISNULL(aG.CorrectFlg, 0) AS CorrectFlg,
                            ISNULL(aG.Ratio, 0.0) AS Ratio,
                            ROW_NUMBER() OVER (PARTITION BY aG.EventQuestionID, aG.EventUserID ORDER BY aG.id DESC) AS rn
                        FROM [OP].[tblAnswer] aG
                        JOIN ExtraStoppedAnswerableQuestions saq ON saq.EventQuestionID = aG.EventQuestionID
                        WHERE aG.ActiveFlg = 1
                    )
                    SELECT
                        @ILE_GlobalAnsweredTotal = COUNT(*),
                        @ILE_GlobalCorrectTotal  = ISNULL(SUM(CASE WHEN CorrectFlg = 1 AND Ratio >= 1.0 THEN 1 ELSE 0 END), 0)
                    FROM ExtraLatestEventAnswers
                    WHERE rn = 1;

                    SET @ILE_GlobalCorrectPct = CASE
                        WHEN @ILE_GlobalAnsweredTotal > 0
                        THEN CAST(ROUND(CAST(@ILE_GlobalCorrectTotal AS DECIMAL(12,4)) * 100.0 / CAST(@ILE_GlobalAnsweredTotal AS DECIMAL(12,4)), 2) AS DECIMAL(5,2))
                        ELSE CAST(0.00 AS DECIMAL(5,2))
                    END;

                    SELECT TOP 1
                        @ILE_NextEventQuestionID = eqN.id,
                        @ILE_NextTypeCode        = qtN.Code,
                        @ILE_NextTypeLabel       = qtN.Name
                    FROM [OP].[tblEventQuestion] eqN
                    JOIN [OP].[tblQuestion] qN ON eqN.QuestionID = qN.id
                    JOIN [OP].[tblQuestionType] qtN ON qN.QuestionTypeID = qtN.id
                    WHERE eqN.EventID = @EventID
                      AND eqN.RoundID = @ILE_RoundID
                      AND eqN.ActiveFlg = 1
                      AND eqN.id != @ILE_EventQuestionID
                      AND eqN.StatusCode IN ('pending', 'active')
                    ORDER BY
                        CASE WHEN eqN.SortIndex > ISNULL(@ILE_SortIndex, 0) THEN 0 ELSE 1 END,
                        eqN.SortIndex ASC,
                        eqN.id ASC;
                END

                -- If OP.tblEventQuestion NOW stats are 0 / missing fastest, compute from latest active answers (like Op.StopQuestion)
                IF @ILE_Now_SubmittedTotal = 0 OR (@ILE_Now_CorrectTotal > 0 AND @ILE_Now_FastestElapsedSec IS NULL)
                BEGIN
                    SELECT a.EventUserID, tm.TeamID, a.id AS AnswerID, a.ReceivedAtUtc,
                           CASE WHEN ISNULL(a.Ratio, 0.0) < 0.0 THEN 0.0 WHEN ISNULL(a.Ratio, 0.0) > 1.0 THEN 1.0 ELSE ISNULL(a.Ratio, 0.0) END AS Ratio,
                           ISNULL(a.ElapsedMs, 0) AS ElapsedMs,
                           ISNULL(a.CorrectFlg, 0) AS CorrectFlg
                    INTO #ILE_LatestAnswers
                    FROM (SELECT EventUserID, MAX(id) AS id FROM [OP].[tblAnswer] WHERE EventQuestionID = @ILE_EventQuestionID AND ActiveFlg = 1 GROUP BY EventUserID) latest
                    JOIN [OP].[tblAnswer] a ON latest.id = a.id
                    LEFT JOIN [OP].[tblTeamMember] tm ON a.EventUserID = tm.EventUserID AND tm.ActiveFlg = 1;

                    DECLARE @ILE_LA_SubmittedTotal INT = ISNULL((SELECT COUNT(DISTINCT EventUserID) FROM #ILE_LatestAnswers), 0);
                    DECLARE @ILE_LA_CorrectTotal INT = ISNULL((SELECT COUNT(DISTINCT EventUserID) FROM #ILE_LatestAnswers WHERE CorrectFlg = 1 AND Ratio >= 1.0), 0);
                    DECLARE @ILE_LA_FastestEventUserID BIGINT = NULL,
                            @ILE_LA_FastestNickname NVARCHAR(200) = NULL,
                            @ILE_LA_FastestTeamName NVARCHAR(200) = NULL,
                            @ILE_LA_FastestElapsedSec DECIMAL(8,3) = NULL;

                    SELECT TOP 1
                        @ILE_LA_FastestEventUserID = la.EventUserID,
                        @ILE_LA_FastestNickname = COALESCE(
                            NULLIF(LTRIM(RTRIM(u.Nickname)), N''),
                            NULLIF(LTRIM(RTRIM(CONCAT(ISNULL(u.FirstName, N''), N' ', ISNULL(u.LastName, N'')))), N'')
                        ),
                        @ILE_LA_FastestTeamName = k.Name,
                        @ILE_LA_FastestElapsedSec = CAST(la.ElapsedMs AS DECIMAL(8,3)) / 1000.0
                    FROM #ILE_LatestAnswers la
                    LEFT JOIN [EJ].[tblEventUser] eu ON eu.id = la.EventUserID
                    LEFT JOIN [EJ].[tblUser] u ON u.id = eu.UserID
                    LEFT JOIN [OP].[tblTeam] t ON t.id = la.TeamID AND t.EventID = @EventID AND t.ActiveFlg = 1
                    LEFT JOIN [OP].[tblKabala] k ON k.id = t.KabalaID
                    WHERE la.CorrectFlg = 1 AND la.Ratio >= 1.0 AND la.ElapsedMs >= 0
                    ORDER BY la.ElapsedMs ASC, la.ReceivedAtUtc ASC, la.AnswerID ASC;

                    DROP TABLE #ILE_LatestAnswers;

                    IF @ILE_Now_SubmittedTotal = 0 AND @ILE_LA_SubmittedTotal > 0
                    BEGIN
                        SET @ILE_Now_SubmittedTotal = @ILE_LA_SubmittedTotal;
                        SET @ILE_Now_CorrectTotal = @ILE_LA_CorrectTotal;
                    END

                    IF @ILE_Now_FastestElapsedSec IS NULL AND @ILE_LA_FastestElapsedSec IS NOT NULL
                    BEGIN
                        SET @ILE_Now_FastestElapsedSec = @ILE_LA_FastestElapsedSec;
                        SET @ILE_Now_FastestNickname = @ILE_LA_FastestNickname;
                        SET @ILE_Now_FastestTeamName = @ILE_LA_FastestTeamName;
                        IF @ILE_FastestEventUserID IS NULL SET @ILE_FastestEventUserID = @ILE_LA_FastestEventUserID;
                    END
                END

                -- Fallback to tblEventQuestionRecap if EQ and answers yielded 0
                IF @ILE_Now_SubmittedTotal = 0 AND @ILE_AnsweredCount > 0
                BEGIN
                    SET @ILE_Now_SubmittedTotal = @ILE_AnsweredCount;
                    SET @ILE_Now_CorrectTotal = @ILE_CorrectCount;
                END
                IF @ILE_Now_FastestElapsedSec IS NULL AND @ILE_FastestElapsedMs IS NOT NULL AND @ILE_FastestElapsedMs >= 0
                BEGIN
                    SET @ILE_Now_FastestElapsedSec = CAST(@ILE_FastestElapsedMs AS DECIMAL(8,3)) / 1000.0;
                    SET @ILE_Now_FastestNickname = @ILE_FastestNickname;
                    SET @ILE_Now_FastestTeamName = @ILE_FastestTeamName;
                END

                -- Fallback for NOW reactions from tblQuestionReactionLog (or tblQuestionReaction) if EQ counters are 0
                IF (@ILE_Now_ReactHeart + @ILE_Now_ReactLaugh + @ILE_Now_ReactFire + @ILE_Now_ReactSad + @ILE_Now_ReactPoop) = 0
                BEGIN
                    DECLARE @ILE_Log_HasReact BIT = 0,
                            @ILE_Log_ReactHeart INT = 0,
                            @ILE_Log_ReactLaugh INT = 0,
                            @ILE_Log_ReactFire INT = 0,
                            @ILE_Log_ReactSad INT = 0,
                            @ILE_Log_ReactPoop INT = 0;

                    IF OBJECT_ID('[OP].[tblQuestionReactionLog]', 'U') IS NOT NULL
                    BEGIN
                        SELECT
                            @ILE_Log_HasReact   = CASE WHEN COUNT(*) > 0 THEN 1 ELSE 0 END,
                            @ILE_Log_ReactHeart = ISNULL(SUM(CASE WHEN ReactionKey = N'heart' THEN 1 ELSE 0 END), 0),
                            @ILE_Log_ReactLaugh = ISNULL(SUM(CASE WHEN ReactionKey = N'laugh' THEN 1 ELSE 0 END), 0),
                            @ILE_Log_ReactFire  = ISNULL(SUM(CASE WHEN ReactionKey = N'fire'  THEN 1 ELSE 0 END), 0),
                            @ILE_Log_ReactSad   = ISNULL(SUM(CASE WHEN ReactionKey = N'sad'   THEN 1 ELSE 0 END), 0),
                            @ILE_Log_ReactPoop  = ISNULL(SUM(CASE WHEN ReactionKey = N'poop'  THEN 1 ELSE 0 END), 0)
                        FROM [OP].[tblQuestionReactionLog]
                        WHERE EventQuestionID = @ILE_EventQuestionID;
                    END

                    IF @ILE_Log_HasReact = 1
                    BEGIN
                        SET @ILE_Now_ReactHeart = @ILE_Log_ReactHeart;
                        SET @ILE_Now_ReactLaugh = @ILE_Log_ReactLaugh;
                        SET @ILE_Now_ReactFire  = @ILE_Log_ReactFire;
                        SET @ILE_Now_ReactSad   = @ILE_Log_ReactSad;
                        SET @ILE_Now_ReactPoop  = @ILE_Log_ReactPoop;
                    END
                    ELSE IF OBJECT_ID('[OP].[tblQuestionReaction]', 'U') IS NOT NULL
                    BEGIN
                        SELECT
                            @ILE_Now_ReactHeart = ISNULL(SUM(CASE WHEN LOWER(LTRIM(RTRIM(Glyph))) = N'heart'
                                OR LTRIM(RTRIM(Glyph)) COLLATE Latin1_General_100_BIN2 IN (NCHAR(0x2764) + NCHAR(0xFE0F), NCHAR(0x2764), NCHAR(0x2665) + NCHAR(0xFE0F), NCHAR(0x2665))
                                THEN 1 ELSE 0 END), 0),
                            @ILE_Now_ReactLaugh = ISNULL(SUM(CASE WHEN LOWER(LTRIM(RTRIM(Glyph))) = N'laugh'
                                OR LTRIM(RTRIM(Glyph)) COLLATE Latin1_General_100_BIN2 IN (NCHAR(0xD83D) + NCHAR(0xDE02), NCHAR(0xD83E) + NCHAR(0xDD23))
                                THEN 1 ELSE 0 END), 0),
                            @ILE_Now_ReactFire  = ISNULL(SUM(CASE WHEN LOWER(LTRIM(RTRIM(Glyph))) = N'fire'
                                OR LTRIM(RTRIM(Glyph)) COLLATE Latin1_General_100_BIN2 = (NCHAR(0xD83D) + NCHAR(0xDD25))
                                THEN 1 ELSE 0 END), 0),
                            @ILE_Now_ReactSad   = ISNULL(SUM(CASE WHEN LOWER(LTRIM(RTRIM(Glyph))) = N'sad'
                                OR LTRIM(RTRIM(Glyph)) COLLATE Latin1_General_100_BIN2 IN (NCHAR(0xD83D) + NCHAR(0xDE22), NCHAR(0xD83D) + NCHAR(0xDE2D))
                                THEN 1 ELSE 0 END), 0),
                            @ILE_Now_ReactPoop  = ISNULL(SUM(CASE WHEN LOWER(LTRIM(RTRIM(Glyph))) = N'poop'
                                OR LTRIM(RTRIM(Glyph)) COLLATE Latin1_General_100_BIN2 = (NCHAR(0xD83D) + NCHAR(0xDCA9))
                                THEN 1 ELSE 0 END), 0)
                        FROM [OP].[tblQuestionReaction]
                        WHERE EventQuestionID = @ILE_EventQuestionID
                          AND ActiveFlg = 1;
                    END
                END

                -- Sync flat legacy NOW vars with resolved NOW stats
                SET @ILE_AnsweredCount = @ILE_Now_SubmittedTotal;
                SET @ILE_CorrectCount = @ILE_Now_CorrectTotal;
                SET @ILE_FastestNickname = @ILE_Now_FastestNickname;
                SET @ILE_FastestTeamName = @ILE_Now_FastestTeamName;
                SET @ILE_FastestElapsedMs = CASE
                    WHEN @ILE_Now_FastestElapsedSec IS NOT NULL
                    THEN CAST(ROUND(@ILE_Now_FastestElapsedSec * 1000.0, 0) AS INT)
                    ELSE NULL
                END;

                DECLARE @ILE_CorrectPct DECIMAL(5,2) = CASE
                    WHEN @ILE_Now_SubmittedTotal > 0
                    THEN CAST(ROUND(CAST(@ILE_Now_CorrectTotal AS DECIMAL(12,4)) * 100.0 / CAST(@ILE_Now_SubmittedTotal AS DECIMAL(12,4)), 2) AS DECIMAL(5,2))
                    ELSE CAST(0.00 AS DECIMAL(5,2))
                END;

                -- FastestRecordBroken: true when Now.FastestElapsedSec is non-null and strictly beats tblQuestion.FastestElapsedSec (or tblQuestion has no record)
                DECLARE @ILE_FastestRecordBroken BIT = CASE
                    WHEN @ILE_Now_FastestElapsedSec IS NOT NULL
                     AND (@ILE_Q_FastestElapsedSec IS NULL OR @ILE_Now_FastestElapsedSec < @ILE_Q_FastestElapsedSec)
                    THEN CAST(1 AS BIT)
                    ELSE CAST(0 AS BIT)
                END;

                -- Effective ALL-TIME stats (includes unsynced current EQ when SyncFlg = 0; avoids double-count when SyncFlg = 1)
                DECLARE @ILE_AT_SubmittedTotal INT = @ILE_Q_SubmittedTotal + CASE WHEN @ILE_SyncFlg = 0 THEN @ILE_Now_SubmittedTotal ELSE 0 END;
                DECLARE @ILE_AT_CorrectTotal INT   = @ILE_Q_CorrectTotal   + CASE WHEN @ILE_SyncFlg = 0 THEN @ILE_Now_CorrectTotal   ELSE 0 END;
                DECLARE @ILE_AT_ReactHeart INT     = @ILE_Q_ReactHeart     + CASE WHEN @ILE_SyncFlg = 0 THEN @ILE_Now_ReactHeart     ELSE 0 END;
                DECLARE @ILE_AT_ReactLaugh INT     = @ILE_Q_ReactLaugh     + CASE WHEN @ILE_SyncFlg = 0 THEN @ILE_Now_ReactLaugh     ELSE 0 END;
                DECLARE @ILE_AT_ReactFire INT      = @ILE_Q_ReactFire      + CASE WHEN @ILE_SyncFlg = 0 THEN @ILE_Now_ReactFire      ELSE 0 END;
                DECLARE @ILE_AT_ReactSad INT       = @ILE_Q_ReactSad       + CASE WHEN @ILE_SyncFlg = 0 THEN @ILE_Now_ReactSad       ELSE 0 END;
                DECLARE @ILE_AT_ReactPoop INT      = @ILE_Q_ReactPoop      + CASE WHEN @ILE_SyncFlg = 0 THEN @ILE_Now_ReactPoop      ELSE 0 END;

                DECLARE @ILE_AT_FastestElapsedSec DECIMAL(8,3) = @ILE_Q_FastestElapsedSec;
                DECLARE @ILE_AT_FastestNickname NVARCHAR(200)  = @ILE_Q_FastestNickname;
                DECLARE @ILE_AT_FastestTeamName NVARCHAR(200)  = @ILE_Q_FastestTeamName;

                IF @ILE_SyncFlg = 0
                   AND @ILE_Now_FastestElapsedSec IS NOT NULL
                   AND (@ILE_Q_FastestElapsedSec IS NULL OR @ILE_Now_FastestElapsedSec < @ILE_Q_FastestElapsedSec)
                BEGIN
                    SET @ILE_AT_FastestElapsedSec = @ILE_Now_FastestElapsedSec;
                    SET @ILE_AT_FastestNickname   = @ILE_Now_FastestNickname;
                    SET @ILE_AT_FastestTeamName   = @ILE_Now_FastestTeamName;
                END

                DECLARE @ILE_AT_FastestElapsedMs INT = CASE
                    WHEN @ILE_AT_FastestElapsedSec IS NOT NULL
                    THEN CAST(ROUND(@ILE_AT_FastestElapsedSec * 1000.0, 0) AS INT)
                    ELSE NULL
                END;

                DECLARE @ILE_AT_CorrectPct DECIMAL(5,2) = CASE
                    WHEN @ILE_AT_SubmittedTotal > 0
                    THEN CAST(ROUND(CAST(@ILE_AT_CorrectTotal AS DECIMAL(12,4)) * 100.0 / CAST(@ILE_AT_SubmittedTotal AS DECIMAL(12,4)), 2) AS DECIMAL(5,2))
                    ELSE CAST(0.00 AS DECIMAL(5,2))
                END;

                -- Build NOW Reactions[] array from all 5 canonical emoji counters
                DECLARE @ILE_NowReactionsSummaryJson NVARCHAR(MAX) = ISNULL((
                    SELECT rItem.Glyph AS Glyph, rItem.[Count] AS [Count]
                    FROM (VALUES
                        (1, NCHAR(0x2764) + NCHAR(0xFE0F), @ILE_Now_ReactHeart),
                        (2, NCHAR(0xD83D) + NCHAR(0xDE02), @ILE_Now_ReactLaugh),
                        (3, NCHAR(0xD83D) + NCHAR(0xDD25), @ILE_Now_ReactFire),
                        (4, NCHAR(0xD83D) + NCHAR(0xDE22), @ILE_Now_ReactSad),
                        (5, NCHAR(0xD83D) + NCHAR(0xDCA9), @ILE_Now_ReactPoop)
                    ) AS rItem(SortOrd, Glyph, [Count])
                    WHERE rItem.[Count] > 0
                    ORDER BY rItem.[Count] DESC, rItem.SortOrd ASC
                    FOR JSON PATH
                ), N'[]');

                SET @ILE_ReactionSummaryJson = @ILE_NowReactionsSummaryJson;
                IF @ILE_HasRecap = 1 AND OBJECT_ID('[OP].[tblEventQuestionRecap]', 'U') IS NOT NULL
                BEGIN
                    UPDATE [OP].[tblEventQuestionRecap]
                    SET ReactionSummaryJson = @ILE_ReactionSummaryJson
                    WHERE EventQuestionID = @ILE_EventQuestionID
                      AND EventID = @EventID;
                END

                DECLARE @ILE_TopReactionJson NVARCHAR(MAX) = (
                    SELECT TOP 1
                        JSON_VALUE(value, '$.Glyph') AS Glyph,
                        TRY_CAST(JSON_VALUE(value, '$.Count') AS INT) AS [Count]
                    FROM OPENJSON(@ILE_ReactionSummaryJson)
                    ORDER BY TRY_CAST([key] AS INT) ASC
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                );

                DECLARE @ILE_NextNo INT = NULL;
                IF @ILE_NextEventQuestionID IS NOT NULL
                BEGIN
                    SELECT @ILE_NextNo = eqN.SortIndex
                    FROM [OP].[tblEventQuestion] eqN
                    WHERE eqN.id = @ILE_NextEventQuestionID
                      AND eqN.EventID = @EventID;
                END

                DECLARE @ILE_NextJson NVARCHAR(MAX) = NULL;
                IF @ILE_NextEventQuestionID IS NOT NULL OR @ILE_NextTypeCode IS NOT NULL OR @ILE_NextTypeLabel IS NOT NULL
                BEGIN
                    SET @ILE_NextJson = (
                        SELECT
                            @ILE_NextEventQuestionID AS EventQuestionID,
                            @ILE_NextEventQuestionID AS ExtraQuestionID,
                            @ILE_NextNo AS No,
                            @ILE_RoundQuestionCount AS Total,
                            @ILE_NextTypeCode AS TypeCode,
                            @ILE_NextTypeLabel AS TypeLabel
                        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                    );
                END

                DECLARE @ILE_FastestJson NVARCHAR(MAX) = NULL;
                IF @ILE_Now_FastestElapsedSec IS NOT NULL
                BEGIN
                    SET @ILE_FastestJson = (
                        SELECT
                            @ILE_FastestEventUserID AS EventUserID,
                            @ILE_FastestNickname AS Nickname,
                            @ILE_FastestTeamName AS TeamName,
                            @ILE_FastestElapsedMs AS ElapsedMs,
                            @ILE_Now_FastestElapsedSec AS ElapsedSec
                        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                    );
                END

                DECLARE @ILE_Now_FastestObjJson NVARCHAR(MAX) = NULL;
                IF @ILE_Now_FastestElapsedSec IS NOT NULL
                BEGIN
                    SET @ILE_Now_FastestObjJson = (
                        SELECT
                            @ILE_Now_FastestElapsedSec AS ElapsedSec,
                            @ILE_FastestElapsedMs AS ElapsedMs,
                            @ILE_Now_FastestNickname AS Nickname,
                            @ILE_Now_FastestTeamName AS TeamName
                        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                    );
                END

                DECLARE @ILE_AT_FastestObjJson NVARCHAR(MAX) = NULL;
                IF @ILE_AT_FastestElapsedSec IS NOT NULL
                BEGIN
                    SET @ILE_AT_FastestObjJson = (
                        SELECT
                            @ILE_AT_FastestElapsedSec AS ElapsedSec,
                            @ILE_AT_FastestElapsedMs AS ElapsedMs,
                            @ILE_AT_FastestNickname AS Nickname,
                            @ILE_AT_FastestTeamName AS TeamName
                        FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                    );
                END

                DECLARE @ILE_Now_ReactionsObjJson NVARCHAR(MAX) = (
                    SELECT
                        @ILE_Now_ReactHeart AS Heart,
                        @ILE_Now_ReactLaugh AS Laugh,
                        @ILE_Now_ReactFire  AS Fire,
                        @ILE_Now_ReactSad   AS Sad,
                        @ILE_Now_ReactPoop  AS Poop
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                );

                DECLARE @ILE_AT_ReactionsObjJson NVARCHAR(MAX) = (
                    SELECT
                        @ILE_AT_ReactHeart AS Heart,
                        @ILE_AT_ReactLaugh AS Laugh,
                        @ILE_AT_ReactFire  AS Fire,
                        @ILE_AT_ReactSad   AS Sad,
                        @ILE_AT_ReactPoop  AS Poop
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                );

                DECLARE @ILE_NowJson NVARCHAR(MAX) = (
                    SELECT
                        @ILE_Now_SubmittedTotal AS SubmittedTotal,
                        @ILE_Now_CorrectTotal AS CorrectTotal,
                        @ILE_CorrectPct AS CorrectPct,
                        @ILE_Now_FastestElapsedSec AS FastestElapsedSec,
                        @ILE_Now_FastestNickname AS FastestNickname,
                        @ILE_Now_FastestTeamName AS FastestTeamName,
                        JSON_QUERY(@ILE_Now_FastestObjJson) AS Fastest,
                        JSON_QUERY(@ILE_Now_ReactionsObjJson) AS Reactions,
                        @ILE_Now_ReactHeart AS ReactHeart,
                        @ILE_Now_ReactLaugh AS ReactLaugh,
                        @ILE_Now_ReactFire AS ReactFire,
                        @ILE_Now_ReactSad AS ReactSad,
                        @ILE_Now_ReactPoop AS ReactPoop
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                );

                DECLARE @ILE_AllTimeJson NVARCHAR(MAX) = (
                    SELECT
                        @ILE_AT_SubmittedTotal AS SubmittedTotal,
                        @ILE_AT_CorrectTotal AS CorrectTotal,
                        @ILE_AT_CorrectPct AS CorrectPct,
                        @ILE_AT_FastestElapsedSec AS FastestElapsedSec,
                        @ILE_AT_FastestNickname AS FastestNickname,
                        @ILE_AT_FastestTeamName AS FastestTeamName,
                        JSON_QUERY(@ILE_AT_FastestObjJson) AS Fastest,
                        JSON_QUERY(@ILE_AT_ReactionsObjJson) AS Reactions,
                        @ILE_AT_ReactHeart AS ReactHeart,
                        @ILE_AT_ReactLaugh AS ReactLaugh,
                        @ILE_AT_ReactFire AS ReactFire,
                        @ILE_AT_ReactSad AS ReactSad,
                        @ILE_AT_ReactPoop AS ReactPoop
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                );

                DECLARE @ILE_GlobalJson NVARCHAR(MAX) = (
                    SELECT
                        @ILE_GlobalAnsweredTotal AS AnsweredTotal,
                        @ILE_GlobalCorrectTotal AS CorrectTotal,
                        @ILE_GlobalCorrectPct AS CorrectPct
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
                );

                -- Human-readable correct answer text for TV interlude summary (per question type)
                DECLARE @ILE_CorrectAnswerText NVARCHAR(MAX) = NULL;
                IF @ILE_TypeCode IN (N'single', N'multi')
                BEGIN
                    SELECT @ILE_CorrectAnswerText = STRING_AGG(CAST(x.Val AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.OptId ASC)
                    FROM (
                        SELECT
                            COALESCE(qo.id, ca.id) AS OptId,
                            ISNULL(qo.SortIndex, ISNULL(ca.SortIndex, 999)) AS SortOrd,
                            COALESCE(NULLIF(LTRIM(RTRIM(qo.Value)), N''), NULLIF(LTRIM(RTRIM(ca.TextValue)), N'')) AS Val,
                            ROW_NUMBER() OVER (PARTITION BY COALESCE(qo.id, -ca.id) ORDER BY ca.id ASC) AS Rn
                        FROM [OP].[tblQuestionCorrectAnswer] ca
                        LEFT JOIN [OP].[tblQuestionOption] qo
                          ON qo.id = ca.OptionID AND qo.QuestionID = @ILE_QuestionID
                        WHERE ca.QuestionID = @ILE_QuestionID
                    ) x
                    WHERE x.Rn = 1 AND x.Val IS NOT NULL;
                END
                ELSE IF @ILE_TypeCode = N'order'
                BEGIN
                    SELECT @ILE_CorrectAnswerText = STRING_AGG(CAST(x.Val AS NVARCHAR(MAX)), N' ' + NCHAR(0x2192) + N' ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.OptId ASC)
                    FROM (
                        SELECT
                            COALESCE(qo.id, ca.id) AS OptId,
                            COALESCE(ca.SortIndex, qo.SortIndex, 999) AS SortOrd,
                            COALESCE(NULLIF(LTRIM(RTRIM(qo.Value)), N''), NULLIF(LTRIM(RTRIM(ca.TextValue)), N'')) AS Val,
                            ROW_NUMBER() OVER (PARTITION BY COALESCE(qo.id, -ca.id) ORDER BY COALESCE(ca.SortIndex, qo.SortIndex, 999) ASC, ca.id ASC) AS Rn
                        FROM [OP].[tblQuestionCorrectAnswer] ca
                        LEFT JOIN [OP].[tblQuestionOption] qo
                          ON qo.id = ca.OptionID AND qo.QuestionID = @ILE_QuestionID
                        WHERE ca.QuestionID = @ILE_QuestionID
                    ) x
                    WHERE x.Rn = 1 AND x.Val IS NOT NULL;
                END
                ELSE IF @ILE_TypeCode = N'match'
                BEGIN
                    SELECT @ILE_CorrectAnswerText = STRING_AGG(CAST(x.PairText AS NVARCHAR(MAX)), N'; ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.OptId ASC)
                    FROM (
                        SELECT
                            qoL.id AS OptId,
                            ISNULL(qoL.SortIndex, 999) AS SortOrd,
                            LTRIM(RTRIM(qoL.Value)) + N' ' + NCHAR(0x2192) + N' ' + LTRIM(RTRIM(qoR.Value)) AS PairText,
                            ROW_NUMBER() OVER (PARTITION BY qoL.id ORDER BY ca.id ASC) AS Rn
                        FROM [OP].[tblQuestionCorrectAnswer] ca
                        JOIN [OP].[tblQuestionOption] qoL
                          ON qoL.id = ca.OptionID AND qoL.QuestionID = @ILE_QuestionID
                        JOIN [OP].[tblQuestionOption] qoR
                          ON qoR.id = ca.MatchOptionID AND qoR.QuestionID = @ILE_QuestionID
                        WHERE ca.QuestionID = @ILE_QuestionID
                          AND NULLIF(LTRIM(RTRIM(qoL.Value)), N'') IS NOT NULL
                          AND NULLIF(LTRIM(RTRIM(qoR.Value)), N'') IS NOT NULL
                    ) x
                    WHERE x.Rn = 1;
                END
                ELSE IF @ILE_TypeCode = N'category'
                BEGIN
                    SELECT @ILE_CorrectAnswerText = STRING_AGG(CAST(catGrp.CatName + N': ' + catGrp.ItemsList AS NVARCHAR(MAX)), N'; ') WITHIN GROUP (ORDER BY catGrp.MinSort ASC, catGrp.CatName ASC)
                    FROM (
                        SELECT
                            dedup.CatName,
                            MIN(dedup.SortOrd) AS MinSort,
                            STRING_AGG(CAST(dedup.ItemName AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY dedup.SortOrd ASC, dedup.OptId ASC) AS ItemsList
                        FROM (
                            SELECT
                                qoL.id AS OptId,
                                ISNULL(qoL.SortIndex, 999) AS SortOrd,
                                LTRIM(RTRIM(qoL.Value)) AS ItemName,
                                CAST(LTRIM(RTRIM(qoR.Value)) AS NVARCHAR(400)) AS CatName,
                                ROW_NUMBER() OVER (PARTITION BY qoL.id ORDER BY ca.id ASC) AS Rn
                            FROM [OP].[tblQuestionCorrectAnswer] ca
                            JOIN [OP].[tblQuestionOption] qoL
                              ON qoL.id = ca.OptionID AND qoL.QuestionID = @ILE_QuestionID
                            JOIN [OP].[tblQuestionOption] qoR
                              ON qoR.id = ca.MatchOptionID AND qoR.QuestionID = @ILE_QuestionID
                            WHERE ca.QuestionID = @ILE_QuestionID
                              AND NULLIF(LTRIM(RTRIM(qoL.Value)), N'') IS NOT NULL
                              AND NULLIF(LTRIM(RTRIM(qoR.Value)), N'') IS NOT NULL
                        ) dedup
                        WHERE dedup.Rn = 1
                        GROUP BY dedup.CatName
                    ) catGrp;
                END
                ELSE IF @ILE_TypeCode = N'freetext'
                BEGIN
                    SELECT @ILE_CorrectAnswerText = STRING_AGG(CAST(ft.PrimaryText AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY ft.MinId ASC)
                    FROM (
                        SELECT
                            MIN(src.CaId) AS MinId,
                            CAST(src.PrimaryText AS NVARCHAR(500)) AS PrimaryText
                        FROM (
                            SELECT
                                ca.id AS CaId,
                                CASE
                                    WHEN CHARINDEX(N'|', rawVal.V) > 0
                                    THEN COALESCE(NULLIF(LTRIM(RTRIM(LEFT(rawVal.V, CHARINDEX(N'|', rawVal.V) - 1))), N''), rawVal.V)
                                    ELSE rawVal.V
                                END AS PrimaryText
                            FROM [OP].[tblQuestionCorrectAnswer] ca
                            LEFT JOIN [OP].[tblQuestionOption] qo
                              ON qo.id = ca.OptionID AND qo.QuestionID = @ILE_QuestionID
                            CROSS APPLY (
                                SELECT COALESCE(NULLIF(LTRIM(RTRIM(ca.TextValue)), N''), NULLIF(LTRIM(RTRIM(qo.Value)), N'')) AS V
                            ) rawVal
                            WHERE ca.QuestionID = @ILE_QuestionID
                              AND rawVal.V IS NOT NULL
                        ) src
                        WHERE NULLIF(LTRIM(RTRIM(src.PrimaryText)), N'') IS NOT NULL
                        GROUP BY CAST(src.PrimaryText AS NVARCHAR(500))
                    ) ft;
                END
                ELSE
                BEGIN
                    SELECT @ILE_CorrectAnswerText = STRING_AGG(CAST(x.Val AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.CaId ASC)
                    FROM (
                        SELECT
                            ca.id AS CaId,
                            ISNULL(qo.SortIndex, ISNULL(ca.SortIndex, 999)) AS SortOrd,
                            COALESCE(NULLIF(LTRIM(RTRIM(qo.Value)), N''), NULLIF(LTRIM(RTRIM(ca.TextValue)), N'')) AS Val
                        FROM [OP].[tblQuestionCorrectAnswer] ca
                        LEFT JOIN [OP].[tblQuestionOption] qo
                          ON qo.id = ca.OptionID AND qo.QuestionID = @ILE_QuestionID
                        WHERE ca.QuestionID = @ILE_QuestionID
                    ) x
                    WHERE x.Val IS NOT NULL;
                END

                SET @ILE_CorrectAnswerText = NULLIF(LTRIM(RTRIM(@ILE_CorrectAnswerText)), N'');
                DECLARE @ILE_ShowCorrect BIT = CASE WHEN @ILE_CorrectAnswerText IS NOT NULL THEN 1 ELSE 0 END;

                DECLARE @ExtraInterludeJson NVARCHAR(MAX) = (
                    SELECT
                        N'interlude' AS Screen,
                        N'interlude' AS Face,
                        N'extra' AS Kind,
                        @ILE_EventQuestionID AS ExtraQuestionID,
                        @ILE_EventQuestionID AS EventQuestionID,
                        @ILE_QuestionID AS QuestionID,
                        @ILE_RoundID AS RoundID,
                        @ILE_SortIndex AS SortIndex,
                        @ILE_SortIndex AS QuestionNo,
                        @ILE_RoundQuestionCount AS RoundQuestionCount,
                        @ILE_TopicName AS TopicName,
                        @ILE_TypeCode AS TypeCode,
                        @ILE_TypeLabel AS TypeLabel,
                        @ILE_CorrectAnswerText AS CorrectAnswerText,
                        @ILE_ShowCorrect AS ShowCorrect,
                        @ILE_AnsweredCount AS AnsweredCount,
                        @ILE_CorrectCount AS CorrectCount,
                        @ILE_CorrectPct AS CorrectPct,
                        @ILE_RosterCount AS RosterCount,
                        @ILE_FastestEventUserID AS FastestEventUserID,
                        @ILE_FastestNickname AS FastestNickname,
                        @ILE_FastestTeamName AS FastestTeamName,
                        @ILE_FastestElapsedMs AS FastestElapsedMs,
                        @ILE_Now_FastestElapsedSec AS FastestElapsedSec,
                        @ILE_FastestRecordBroken AS FastestRecordBroken,
                        JSON_QUERY(@ILE_FastestJson) AS Fastest,
                        JSON_QUERY(@ILE_NowJson) AS Now,
                        JSON_QUERY(@ILE_AllTimeJson) AS AllTime,
                        @ILE_GlobalAnsweredTotal AS GlobalAnsweredTotal,
                        @ILE_GlobalCorrectTotal AS GlobalCorrectTotal,
                        @ILE_GlobalCorrectPct AS GlobalCorrectPct,
                        JSON_QUERY(@ILE_GlobalJson) AS [Global],
                        @ILE_NextEventQuestionID AS NextEventQuestionID,
                        @ILE_NextTypeCode AS NextTypeCode,
                        @ILE_NextTypeLabel AS NextTypeLabel,
                        JSON_QUERY(@ILE_NextJson) AS Next,
                        JSON_QUERY(@ILE_ReactionSummaryJson) AS Reactions,
                        JSON_QUERY(@ILE_TopReactionJson) AS TopReaction,
                        ISNULL(@ILE_ComputedAtUtc, @Now) AS ComputedAtUtc,
                        @NextStateVersion AS StateVersion
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                );

                UPDATE [OP].[tblEventSettings]
                SET Screen = 'interlude', ScreenJson = @ExtraInterludeJson, UpdatedAtUtc = @Now
                WHERE EventID = @EventID;

                IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
                    UPDATE [OP].[DisplayCast] SET Face = 'interlude', PayloadJson = @ExtraInterludeJson, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
                ELSE
                    INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, 'interlude', @ExtraInterludeJson, @NextStateVersion, @Now);

                DECLARE @ILE_OutPingObj NVARCHAR(MAX) = @ExtraInterludeJson;
                SET @ILE_OutPingObj = JSON_MODIFY(@ILE_OutPingObj, '$.Action', @Action);
                SET @ILE_OutPingObj = JSON_MODIFY(@ILE_OutPingObj, '$.EventID', @EventID);
                SET @ILE_OutPingObj = JSON_MODIFY(@ILE_OutPingObj, '$.Payload', JSON_QUERY(@ExtraInterludeJson));

                SET @OutPing = @ILE_OutPingObj;
            END
            ELSE
            BEGIN
            DECLARE @IL_EventQuestionID INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.EventQuestionID'))), N'') AS INT)
            );

            IF @IL_EventQuestionID IS NULL
            BEGIN
                SELECT TOP 1 @IL_EventQuestionID = eq.id
                FROM [OP].[tblEventQuestion] eq
                WHERE eq.EventID = @EventID
                  AND eq.ActiveFlg = 1
                  AND eq.StatusCode = 'stopped'
                ORDER BY eq.StoppedAtUtc DESC, eq.id DESC;
            END

            IF @IL_EventQuestionID IS NULL
            BEGIN
                THROW 50041, N'Hiányzó vagy nem található EventQuestionID az interlude képernyőhöz.', 1;
            END

            DECLARE @IL_QuestionID INT = NULL,
                    @IL_RoundID INT = NULL,
                    @IL_SortIndex INT = NULL,
                    @IL_RoundQuestionCount INT = 0,
                    @IL_TopicName NVARCHAR(200) = NULL,
                    @IL_TypeCode NVARCHAR(32) = NULL,
                    @IL_TypeLabel NVARCHAR(100) = NULL,
                    @IL_RoundTypeCode NVARCHAR(50) = NULL,
                    @IL_SyncFlg BIT = 0,
                    @IL_Now_SubmittedTotal INT = 0,
                    @IL_Now_CorrectTotal INT = 0,
                    @IL_Now_ReactHeart INT = 0,
                    @IL_Now_ReactLaugh INT = 0,
                    @IL_Now_ReactFire INT = 0,
                    @IL_Now_ReactSad INT = 0,
                    @IL_Now_ReactPoop INT = 0,
                    @IL_Now_FastestElapsedSec DECIMAL(8,3) = NULL,
                    @IL_Now_FastestNickname NVARCHAR(200) = NULL,
                    @IL_Now_FastestTeamName NVARCHAR(200) = NULL,
                    @IL_Q_SubmittedTotal INT = 0,
                    @IL_Q_CorrectTotal INT = 0,
                    @IL_Q_ReactHeart INT = 0,
                    @IL_Q_ReactLaugh INT = 0,
                    @IL_Q_ReactFire INT = 0,
                    @IL_Q_ReactSad INT = 0,
                    @IL_Q_ReactPoop INT = 0,
                    @IL_Q_FastestElapsedSec DECIMAL(8,3) = NULL,
                    @IL_Q_FastestNickname NVARCHAR(200) = NULL,
                    @IL_Q_FastestTeamName NVARCHAR(200) = NULL;

            SELECT
                @IL_QuestionID           = eq.QuestionID,
                @IL_RoundID              = eq.RoundID,
                @IL_SortIndex            = eq.SortIndex,
                @IL_TopicName            = COALESCE(topR.Name, topQ.Name, rt.Name, N''),
                @IL_TypeCode             = LOWER(LTRIM(RTRIM(qt.Code))),
                @IL_TypeLabel            = qt.Name,
                @IL_RoundTypeCode        = LOWER(LTRIM(RTRIM(rt.Code))),
                @IL_SyncFlg              = ISNULL(eq.SyncFlg, 0),
                @IL_Now_SubmittedTotal   = ISNULL(eq.SubmittedTotal, 0),
                @IL_Now_CorrectTotal     = ISNULL(eq.CorrectTotal, 0),
                @IL_Now_ReactHeart       = ISNULL(eq.ReactHeart, 0),
                @IL_Now_ReactLaugh       = ISNULL(eq.ReactLaugh, 0),
                @IL_Now_ReactFire        = ISNULL(eq.ReactFire, 0),
                @IL_Now_ReactSad         = ISNULL(eq.ReactSad, 0),
                @IL_Now_ReactPoop        = ISNULL(eq.ReactPoop, 0),
                @IL_Now_FastestElapsedSec = eq.FastestElapsedSec,
                @IL_Now_FastestNickname  = eq.FastestNickname,
                @IL_Now_FastestTeamName  = eq.FastestTeamName,
                @IL_Q_SubmittedTotal     = ISNULL(q.SubmittedTotal, 0),
                @IL_Q_CorrectTotal       = ISNULL(q.CorrectTotal, 0),
                @IL_Q_ReactHeart         = ISNULL(q.ReactHeart, 0),
                @IL_Q_ReactLaugh         = ISNULL(q.ReactLaugh, 0),
                @IL_Q_ReactFire          = ISNULL(q.ReactFire, 0),
                @IL_Q_ReactSad           = ISNULL(q.ReactSad, 0),
                @IL_Q_ReactPoop          = ISNULL(q.ReactPoop, 0),
                @IL_Q_FastestElapsedSec  = q.FastestElapsedSec,
                @IL_Q_FastestNickname    = q.FastestNickname,
                @IL_Q_FastestTeamName    = q.FastestTeamName
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
            JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
            LEFT JOIN [OP].[tblTopic] topQ ON q.TopicID = topQ.id
            WHERE eq.id = @IL_EventQuestionID
              AND eq.EventID = @EventID
              AND eq.ActiveFlg = 1;

            IF @IL_RoundID IS NULL
            BEGIN
                THROW 50041, N'A megadott kérdés nem található ennél az eseménynél.', 1;
            END

            -- Opció nélküli (no_options) és extra játék kérdéseknél az interlude kimarad
            IF @IL_TypeCode = N'no_options' OR ISNULL(@IL_RoundTypeCode, N'') != N'main_quiz'
            BEGIN
                COMMIT TRANSACTION;
                SELECT 1 AS ReturnValue, N'Interlude kihagyva (opció nélküli vagy extra játék kérdés).' AS ReturnDescription;
                SELECT TargetGroup, EventName, CustomPayload AS PayloadJson FROM @SignalRTargets;
                SELECT ConnectionId FROM @DisconnectConns;
                RETURN;
            END

            SET @IL_RoundQuestionCount = ISNULL((
                SELECT COUNT(*)
                FROM [OP].[tblEventQuestion]
                WHERE RoundID = @IL_RoundID AND EventID = @EventID AND ActiveFlg = 1
            ), 0);

            DECLARE @IL_AnsweredCount INT = 0,
                    @IL_CorrectCount INT = 0,
                    @IL_RosterCount INT = 0,
                    @IL_FastestEventUserID BIGINT = NULL,
                    @IL_FastestNickname NVARCHAR(200) = NULL,
                    @IL_FastestTeamName NVARCHAR(200) = NULL,
                    @IL_FastestElapsedMs INT = NULL,
                    @IL_GlobalAnsweredTotal INT = 0,
                    @IL_GlobalCorrectTotal INT = 0,
                    @IL_GlobalCorrectPct DECIMAL(5,2) = 0.00,
                    @IL_NextEventQuestionID INT = NULL,
                    @IL_NextTypeCode NVARCHAR(32) = NULL,
                    @IL_NextTypeLabel NVARCHAR(100) = NULL,
                    @IL_ReactionSummaryJson NVARCHAR(MAX) = NULL,
                    @IL_ComputedAtUtc DATETIMEOFFSET = NULL,
                    @IL_HasRecap BIT = 0;

            IF OBJECT_ID('[OP].[tblEventQuestionRecap]', 'U') IS NOT NULL
            BEGIN
                SELECT
                    @IL_AnsweredCount       = rec.AnsweredCount,
                    @IL_CorrectCount        = rec.CorrectCount,
                    @IL_RosterCount         = rec.RosterCount,
                    @IL_FastestEventUserID  = rec.FastestEventUserID,
                    @IL_FastestNickname     = rec.FastestNickname,
                    @IL_FastestTeamName     = rec.FastestTeamName,
                    @IL_FastestElapsedMs    = rec.FastestElapsedMs,
                    @IL_GlobalAnsweredTotal = rec.GlobalAnsweredTotal,
                    @IL_GlobalCorrectTotal  = rec.GlobalCorrectTotal,
                    @IL_GlobalCorrectPct    = rec.GlobalCorrectPct,
                    @IL_NextEventQuestionID = rec.NextEventQuestionID,
                    @IL_NextTypeCode        = rec.NextTypeCode,
                    @IL_NextTypeLabel       = rec.NextTypeLabel,
                    @IL_ReactionSummaryJson = rec.ReactionSummaryJson,
                    @IL_ComputedAtUtc       = rec.ComputedAtUtc,
                    @IL_HasRecap            = 1
                FROM [OP].[tblEventQuestionRecap] rec
                WHERE rec.EventQuestionID = @IL_EventQuestionID
                  AND rec.EventID = @EventID;
            END

            IF @IL_HasRecap = 0
            BEGIN
                SET @IL_RosterCount = ISNULL((
                    SELECT COUNT(DISTINCT tm.EventUserID)
                    FROM [OP].[tblTeamMember] tm
                    JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
                    WHERE t.EventID = @EventID AND t.ActiveFlg = 1 AND tm.ActiveFlg = 1
                ), 0);

                SELECT TOP 1
                    @IL_NextEventQuestionID = eqN.id,
                    @IL_NextTypeCode = qtN.Code,
                    @IL_NextTypeLabel = qtN.Name
                FROM [OP].[tblEventQuestion] eqN
                JOIN [OP].[tblQuestion] qN ON eqN.QuestionID = qN.id
                JOIN [OP].[tblQuestionType] qtN ON qN.QuestionTypeID = qtN.id
                WHERE eqN.EventID = @EventID
                  AND eqN.RoundID = @IL_RoundID
                  AND eqN.ActiveFlg = 1
                  AND eqN.id != @IL_EventQuestionID
                  AND eqN.StatusCode IN ('pending', 'active')
                ORDER BY
                    CASE WHEN eqN.SortIndex > ISNULL(@IL_SortIndex, 0) THEN 0 ELSE 1 END,
                    eqN.SortIndex ASC,
                    eqN.id ASC;
            END

            -- Legacy fallback if EQ stats were still 0 on pre-migration stopped rows
            IF @IL_Now_SubmittedTotal = 0 AND @IL_AnsweredCount > 0
            BEGIN
                SET @IL_Now_SubmittedTotal = @IL_AnsweredCount;
                SET @IL_Now_CorrectTotal = @IL_CorrectCount;
            END
            IF @IL_Now_FastestElapsedSec IS NULL AND @IL_FastestElapsedMs IS NOT NULL AND @IL_FastestElapsedMs >= 0
            BEGIN
                SET @IL_Now_FastestElapsedSec = CAST(@IL_FastestElapsedMs AS DECIMAL(8,3)) / 1000.0;
                SET @IL_Now_FastestNickname = @IL_FastestNickname;
                SET @IL_Now_FastestTeamName = @IL_FastestTeamName;
            END

            -- Sync flat legacy NOW vars with authoritative EQ stats
            SET @IL_AnsweredCount = @IL_Now_SubmittedTotal;
            SET @IL_CorrectCount = @IL_Now_CorrectTotal;
            SET @IL_FastestNickname = @IL_Now_FastestNickname;
            SET @IL_FastestTeamName = @IL_Now_FastestTeamName;
            SET @IL_FastestElapsedMs = CASE
                WHEN @IL_Now_FastestElapsedSec IS NOT NULL
                THEN CAST(ROUND(@IL_Now_FastestElapsedSec * 1000.0, 0) AS INT)
                ELSE NULL
            END;

            DECLARE @IL_CorrectPct DECIMAL(5,2) = CASE
                WHEN @IL_Now_SubmittedTotal > 0
                THEN CAST(ROUND(CAST(@IL_Now_CorrectTotal AS DECIMAL(12,4)) * 100.0 / CAST(@IL_Now_SubmittedTotal AS DECIMAL(12,4)), 2) AS DECIMAL(5,2))
                ELSE CAST(0.00 AS DECIMAL(5,2))
            END;

            -- Effective ALL-TIME stats (includes unsynced current EQ when SyncFlg = 0; avoids double-count when SyncFlg = 1)
            DECLARE @IL_AT_SubmittedTotal INT = @IL_Q_SubmittedTotal + CASE WHEN @IL_SyncFlg = 0 THEN @IL_Now_SubmittedTotal ELSE 0 END;
            DECLARE @IL_AT_CorrectTotal INT   = @IL_Q_CorrectTotal   + CASE WHEN @IL_SyncFlg = 0 THEN @IL_Now_CorrectTotal   ELSE 0 END;
            DECLARE @IL_AT_ReactHeart INT     = @IL_Q_ReactHeart     + CASE WHEN @IL_SyncFlg = 0 THEN @IL_Now_ReactHeart     ELSE 0 END;
            DECLARE @IL_AT_ReactLaugh INT     = @IL_Q_ReactLaugh     + CASE WHEN @IL_SyncFlg = 0 THEN @IL_Now_ReactLaugh     ELSE 0 END;
            DECLARE @IL_AT_ReactFire INT      = @IL_Q_ReactFire      + CASE WHEN @IL_SyncFlg = 0 THEN @IL_Now_ReactFire      ELSE 0 END;
            DECLARE @IL_AT_ReactSad INT       = @IL_Q_ReactSad       + CASE WHEN @IL_SyncFlg = 0 THEN @IL_Now_ReactSad       ELSE 0 END;
            DECLARE @IL_AT_ReactPoop INT      = @IL_Q_ReactPoop      + CASE WHEN @IL_SyncFlg = 0 THEN @IL_Now_ReactPoop      ELSE 0 END;

            DECLARE @IL_AT_FastestElapsedSec DECIMAL(8,3) = @IL_Q_FastestElapsedSec;
            DECLARE @IL_AT_FastestNickname NVARCHAR(200)  = @IL_Q_FastestNickname;
            DECLARE @IL_AT_FastestTeamName NVARCHAR(200)  = @IL_Q_FastestTeamName;

            IF @IL_SyncFlg = 0
               AND @IL_Now_FastestElapsedSec IS NOT NULL
               AND (@IL_Q_FastestElapsedSec IS NULL OR @IL_Now_FastestElapsedSec < @IL_Q_FastestElapsedSec)
            BEGIN
                SET @IL_AT_FastestElapsedSec = @IL_Now_FastestElapsedSec;
                SET @IL_AT_FastestNickname   = @IL_Now_FastestNickname;
                SET @IL_AT_FastestTeamName   = @IL_Now_FastestTeamName;
            END

            DECLARE @IL_AT_FastestElapsedMs INT = CASE
                WHEN @IL_AT_FastestElapsedSec IS NOT NULL
                THEN CAST(ROUND(@IL_AT_FastestElapsedSec * 1000.0, 0) AS INT)
                ELSE NULL
            END;

            DECLARE @IL_AT_CorrectPct DECIMAL(5,2) = CASE
                WHEN @IL_AT_SubmittedTotal > 0
                THEN CAST(ROUND(CAST(@IL_AT_CorrectTotal AS DECIMAL(12,4)) * 100.0 / CAST(@IL_AT_SubmittedTotal AS DECIMAL(12,4)), 2) AS DECIMAL(5,2))
                ELSE CAST(0.00 AS DECIMAL(5,2))
            END;

            -- Build NOW Reactions[] array from all 5 canonical emoji counters (every Op.React counted)
            DECLARE @IL_NowReactionsSummaryJson NVARCHAR(MAX) = ISNULL((
                SELECT rItem.Glyph AS Glyph, rItem.[Count] AS [Count]
                FROM (VALUES
                    (1, NCHAR(0x2764) + NCHAR(0xFE0F), @IL_Now_ReactHeart),
                    (2, NCHAR(0xD83D) + NCHAR(0xDE02), @IL_Now_ReactLaugh),
                    (3, NCHAR(0xD83D) + NCHAR(0xDD25), @IL_Now_ReactFire),
                    (4, NCHAR(0xD83D) + NCHAR(0xDE22), @IL_Now_ReactSad),
                    (5, NCHAR(0xD83D) + NCHAR(0xDCA9), @IL_Now_ReactPoop)
                ) AS rItem(SortOrd, Glyph, [Count])
                WHERE rItem.[Count] > 0
                ORDER BY rItem.[Count] DESC, rItem.SortOrd ASC
                FOR JSON PATH
            ), N'[]');

            SET @IL_ReactionSummaryJson = @IL_NowReactionsSummaryJson;
            IF @IL_HasRecap = 1 AND OBJECT_ID('[OP].[tblEventQuestionRecap]', 'U') IS NOT NULL
            BEGIN
                UPDATE [OP].[tblEventQuestionRecap]
                SET ReactionSummaryJson = @IL_ReactionSummaryJson
                WHERE EventQuestionID = @IL_EventQuestionID
                  AND EventID = @EventID;
            END

            DECLARE @IL_TopReactionJson NVARCHAR(MAX) = (
                SELECT TOP 1
                    JSON_VALUE(value, '$.Glyph') AS Glyph,
                    TRY_CAST(JSON_VALUE(value, '$.Count') AS INT) AS [Count]
                FROM OPENJSON(@IL_ReactionSummaryJson)
                ORDER BY TRY_CAST([key] AS INT) ASC
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @IL_NextNo INT = NULL;
            IF @IL_NextEventQuestionID IS NOT NULL
            BEGIN
                SELECT @IL_NextNo = eqN.SortIndex
                FROM [OP].[tblEventQuestion] eqN
                WHERE eqN.id = @IL_NextEventQuestionID
                  AND eqN.EventID = @EventID;
            END

            DECLARE @IL_NextJson NVARCHAR(MAX) = NULL;
            IF @IL_NextEventQuestionID IS NOT NULL OR @IL_NextTypeCode IS NOT NULL OR @IL_NextTypeLabel IS NOT NULL
            BEGIN
                SET @IL_NextJson = (
                    SELECT
                        @IL_NextEventQuestionID AS EventQuestionID,
                        @IL_NextNo AS No,
                        @IL_RoundQuestionCount AS Total,
                        @IL_NextTypeCode AS TypeCode,
                        @IL_NextTypeLabel AS TypeLabel
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                );
            END

            DECLARE @IL_FastestJson NVARCHAR(MAX) = NULL;
            IF @IL_Now_FastestElapsedSec IS NOT NULL
            BEGIN
                SET @IL_FastestJson = (
                    SELECT
                        @IL_FastestEventUserID AS EventUserID,
                        @IL_FastestNickname AS Nickname,
                        @IL_FastestTeamName AS TeamName,
                        @IL_FastestElapsedMs AS ElapsedMs,
                        @IL_Now_FastestElapsedSec AS ElapsedSec
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                );
            END

            DECLARE @IL_Now_FastestObjJson NVARCHAR(MAX) = NULL;
            IF @IL_Now_FastestElapsedSec IS NOT NULL
            BEGIN
                SET @IL_Now_FastestObjJson = (
                    SELECT
                        @IL_Now_FastestElapsedSec AS ElapsedSec,
                        @IL_FastestElapsedMs AS ElapsedMs,
                        @IL_Now_FastestNickname AS Nickname,
                        @IL_Now_FastestTeamName AS TeamName
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                );
            END

            DECLARE @IL_AT_FastestObjJson NVARCHAR(MAX) = NULL;
            IF @IL_AT_FastestElapsedSec IS NOT NULL
            BEGIN
                SET @IL_AT_FastestObjJson = (
                    SELECT
                        @IL_AT_FastestElapsedSec AS ElapsedSec,
                        @IL_AT_FastestElapsedMs AS ElapsedMs,
                        @IL_AT_FastestNickname AS Nickname,
                        @IL_AT_FastestTeamName AS TeamName
                    FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
                );
            END

            DECLARE @IL_Now_ReactionsObjJson NVARCHAR(MAX) = (
                SELECT
                    @IL_Now_ReactHeart AS Heart,
                    @IL_Now_ReactLaugh AS Laugh,
                    @IL_Now_ReactFire  AS Fire,
                    @IL_Now_ReactSad   AS Sad,
                    @IL_Now_ReactPoop  AS Poop
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @IL_AT_ReactionsObjJson NVARCHAR(MAX) = (
                SELECT
                    @IL_AT_ReactHeart AS Heart,
                    @IL_AT_ReactLaugh AS Laugh,
                    @IL_AT_ReactFire  AS Fire,
                    @IL_AT_ReactSad   AS Sad,
                    @IL_AT_ReactPoop  AS Poop
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @IL_NowJson NVARCHAR(MAX) = (
                SELECT
                    @IL_Now_SubmittedTotal AS SubmittedTotal,
                    @IL_Now_CorrectTotal AS CorrectTotal,
                    @IL_CorrectPct AS CorrectPct,
                    @IL_Now_FastestElapsedSec AS FastestElapsedSec,
                    @IL_Now_FastestNickname AS FastestNickname,
                    @IL_Now_FastestTeamName AS FastestTeamName,
                    JSON_QUERY(@IL_Now_FastestObjJson) AS Fastest,
                    JSON_QUERY(@IL_Now_ReactionsObjJson) AS Reactions,
                    @IL_Now_ReactHeart AS ReactHeart,
                    @IL_Now_ReactLaugh AS ReactLaugh,
                    @IL_Now_ReactFire AS ReactFire,
                    @IL_Now_ReactSad AS ReactSad,
                    @IL_Now_ReactPoop AS ReactPoop
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @IL_AllTimeJson NVARCHAR(MAX) = (
                SELECT
                    @IL_AT_SubmittedTotal AS SubmittedTotal,
                    @IL_AT_CorrectTotal AS CorrectTotal,
                    @IL_AT_CorrectPct AS CorrectPct,
                    @IL_AT_FastestElapsedSec AS FastestElapsedSec,
                    @IL_AT_FastestNickname AS FastestNickname,
                    @IL_AT_FastestTeamName AS FastestTeamName,
                    JSON_QUERY(@IL_AT_FastestObjJson) AS Fastest,
                    JSON_QUERY(@IL_AT_ReactionsObjJson) AS Reactions,
                    @IL_AT_ReactHeart AS ReactHeart,
                    @IL_AT_ReactLaugh AS ReactLaugh,
                    @IL_AT_ReactFire AS ReactFire,
                    @IL_AT_ReactSad AS ReactSad,
                    @IL_AT_ReactPoop AS ReactPoop
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @IL_GlobalJson NVARCHAR(MAX) = (
                SELECT
                    @IL_GlobalAnsweredTotal AS AnsweredTotal,
                    @IL_GlobalCorrectTotal AS CorrectTotal,
                    @IL_GlobalCorrectPct AS CorrectPct
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            -- Human-readable correct answer text for TV interlude summary (per question type)
            DECLARE @IL_CorrectAnswerText NVARCHAR(MAX) = NULL;
            IF @IL_TypeCode IN (N'single', N'multi')
            BEGIN
                SELECT @IL_CorrectAnswerText = STRING_AGG(CAST(x.Val AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.OptId ASC)
                FROM (
                    SELECT
                        COALESCE(qo.id, ca.id) AS OptId,
                        ISNULL(qo.SortIndex, ISNULL(ca.SortIndex, 999)) AS SortOrd,
                        COALESCE(NULLIF(LTRIM(RTRIM(qo.Value)), N''), NULLIF(LTRIM(RTRIM(ca.TextValue)), N'')) AS Val,
                        ROW_NUMBER() OVER (PARTITION BY COALESCE(qo.id, -ca.id) ORDER BY ca.id ASC) AS Rn
                    FROM [OP].[tblQuestionCorrectAnswer] ca
                    LEFT JOIN [OP].[tblQuestionOption] qo
                      ON qo.id = ca.OptionID AND qo.QuestionID = @IL_QuestionID
                    WHERE ca.QuestionID = @IL_QuestionID
                ) x
                WHERE x.Rn = 1 AND x.Val IS NOT NULL;
            END
            ELSE IF @IL_TypeCode = N'order'
            BEGIN
                SELECT @IL_CorrectAnswerText = STRING_AGG(CAST(x.Val AS NVARCHAR(MAX)), N' ' + NCHAR(0x2192) + N' ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.OptId ASC)
                FROM (
                    SELECT
                        COALESCE(qo.id, ca.id) AS OptId,
                        COALESCE(ca.SortIndex, qo.SortIndex, 999) AS SortOrd,
                        COALESCE(NULLIF(LTRIM(RTRIM(qo.Value)), N''), NULLIF(LTRIM(RTRIM(ca.TextValue)), N'')) AS Val,
                        ROW_NUMBER() OVER (PARTITION BY COALESCE(qo.id, -ca.id) ORDER BY COALESCE(ca.SortIndex, qo.SortIndex, 999) ASC, ca.id ASC) AS Rn
                    FROM [OP].[tblQuestionCorrectAnswer] ca
                    LEFT JOIN [OP].[tblQuestionOption] qo
                      ON qo.id = ca.OptionID AND qo.QuestionID = @IL_QuestionID
                    WHERE ca.QuestionID = @IL_QuestionID
                ) x
                WHERE x.Rn = 1 AND x.Val IS NOT NULL;
            END
            ELSE IF @IL_TypeCode = N'match'
            BEGIN
                SELECT @IL_CorrectAnswerText = STRING_AGG(CAST(x.PairText AS NVARCHAR(MAX)), N'; ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.OptId ASC)
                FROM (
                    SELECT
                        qoL.id AS OptId,
                        ISNULL(qoL.SortIndex, 999) AS SortOrd,
                        LTRIM(RTRIM(qoL.Value)) + N' ' + NCHAR(0x2192) + N' ' + LTRIM(RTRIM(qoR.Value)) AS PairText,
                        ROW_NUMBER() OVER (PARTITION BY qoL.id ORDER BY ca.id ASC) AS Rn
                    FROM [OP].[tblQuestionCorrectAnswer] ca
                    JOIN [OP].[tblQuestionOption] qoL
                      ON qoL.id = ca.OptionID AND qoL.QuestionID = @IL_QuestionID
                    JOIN [OP].[tblQuestionOption] qoR
                      ON qoR.id = ca.MatchOptionID AND qoR.QuestionID = @IL_QuestionID
                    WHERE ca.QuestionID = @IL_QuestionID
                      AND NULLIF(LTRIM(RTRIM(qoL.Value)), N'') IS NOT NULL
                      AND NULLIF(LTRIM(RTRIM(qoR.Value)), N'') IS NOT NULL
                ) x
                WHERE x.Rn = 1;
            END
            ELSE IF @IL_TypeCode = N'category'
            BEGIN
                SELECT @IL_CorrectAnswerText = STRING_AGG(CAST(catGrp.CatName + N': ' + catGrp.ItemsList AS NVARCHAR(MAX)), N'; ') WITHIN GROUP (ORDER BY catGrp.MinSort ASC, catGrp.CatName ASC)
                FROM (
                    SELECT
                        dedup.CatName,
                        MIN(dedup.SortOrd) AS MinSort,
                        STRING_AGG(CAST(dedup.ItemName AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY dedup.SortOrd ASC, dedup.OptId ASC) AS ItemsList
                    FROM (
                        SELECT
                            qoL.id AS OptId,
                            ISNULL(qoL.SortIndex, 999) AS SortOrd,
                            LTRIM(RTRIM(qoL.Value)) AS ItemName,
                            CAST(LTRIM(RTRIM(qoR.Value)) AS NVARCHAR(400)) AS CatName,
                            ROW_NUMBER() OVER (PARTITION BY qoL.id ORDER BY ca.id ASC) AS Rn
                        FROM [OP].[tblQuestionCorrectAnswer] ca
                        JOIN [OP].[tblQuestionOption] qoL
                          ON qoL.id = ca.OptionID AND qoL.QuestionID = @IL_QuestionID
                        JOIN [OP].[tblQuestionOption] qoR
                          ON qoR.id = ca.MatchOptionID AND qoR.QuestionID = @IL_QuestionID
                        WHERE ca.QuestionID = @IL_QuestionID
                          AND NULLIF(LTRIM(RTRIM(qoL.Value)), N'') IS NOT NULL
                          AND NULLIF(LTRIM(RTRIM(qoR.Value)), N'') IS NOT NULL
                    ) dedup
                    WHERE dedup.Rn = 1
                    GROUP BY dedup.CatName
                ) catGrp;
            END
            ELSE IF @IL_TypeCode = N'freetext'
            BEGIN
                SELECT @IL_CorrectAnswerText = STRING_AGG(CAST(ft.PrimaryText AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY ft.MinId ASC)
                FROM (
                    SELECT
                        MIN(src.CaId) AS MinId,
                        CAST(src.PrimaryText AS NVARCHAR(500)) AS PrimaryText
                    FROM (
                        SELECT
                            ca.id AS CaId,
                            CASE
                                WHEN CHARINDEX(N'|', rawVal.V) > 0
                                THEN COALESCE(NULLIF(LTRIM(RTRIM(LEFT(rawVal.V, CHARINDEX(N'|', rawVal.V) - 1))), N''), rawVal.V)
                                ELSE rawVal.V
                            END AS PrimaryText
                        FROM [OP].[tblQuestionCorrectAnswer] ca
                        LEFT JOIN [OP].[tblQuestionOption] qo
                          ON qo.id = ca.OptionID AND qo.QuestionID = @IL_QuestionID
                        CROSS APPLY (
                            SELECT COALESCE(NULLIF(LTRIM(RTRIM(ca.TextValue)), N''), NULLIF(LTRIM(RTRIM(qo.Value)), N'')) AS V
                        ) rawVal
                        WHERE ca.QuestionID = @IL_QuestionID
                          AND rawVal.V IS NOT NULL
                    ) src
                    WHERE NULLIF(LTRIM(RTRIM(src.PrimaryText)), N'') IS NOT NULL
                    GROUP BY CAST(src.PrimaryText AS NVARCHAR(500))
                ) ft;
            END
            ELSE
            BEGIN
                SELECT @IL_CorrectAnswerText = STRING_AGG(CAST(x.Val AS NVARCHAR(MAX)), N', ') WITHIN GROUP (ORDER BY x.SortOrd ASC, x.CaId ASC)
                FROM (
                    SELECT
                        ca.id AS CaId,
                        ISNULL(qo.SortIndex, ISNULL(ca.SortIndex, 999)) AS SortOrd,
                        COALESCE(NULLIF(LTRIM(RTRIM(qo.Value)), N''), NULLIF(LTRIM(RTRIM(ca.TextValue)), N'')) AS Val
                    FROM [OP].[tblQuestionCorrectAnswer] ca
                    LEFT JOIN [OP].[tblQuestionOption] qo
                      ON qo.id = ca.OptionID AND qo.QuestionID = @IL_QuestionID
                    WHERE ca.QuestionID = @IL_QuestionID
                ) x
                WHERE x.Val IS NOT NULL;
            END

            SET @IL_CorrectAnswerText = NULLIF(LTRIM(RTRIM(@IL_CorrectAnswerText)), N'');
            DECLARE @IL_ShowCorrect BIT = CASE WHEN @IL_CorrectAnswerText IS NOT NULL THEN 1 ELSE 0 END;

            DECLARE @InterludeJson NVARCHAR(MAX) = (
                SELECT
                    N'interlude' AS Screen,
                    N'interlude' AS Face,
                    @IL_EventQuestionID AS EventQuestionID,
                    @IL_QuestionID AS QuestionID,
                    @IL_RoundID AS RoundID,
                    @IL_SortIndex AS SortIndex,
                    @IL_SortIndex AS QuestionNo,
                    @IL_RoundQuestionCount AS RoundQuestionCount,
                    @IL_TopicName AS TopicName,
                    @IL_TypeCode AS TypeCode,
                    @IL_TypeLabel AS TypeLabel,
                    @IL_CorrectAnswerText AS CorrectAnswerText,
                    @IL_ShowCorrect AS ShowCorrect,
                    @IL_AnsweredCount AS AnsweredCount,
                    @IL_CorrectCount AS CorrectCount,
                    @IL_CorrectPct AS CorrectPct,
                    @IL_RosterCount AS RosterCount,
                    @IL_FastestEventUserID AS FastestEventUserID,
                    @IL_FastestNickname AS FastestNickname,
                    @IL_FastestTeamName AS FastestTeamName,
                    @IL_FastestElapsedMs AS FastestElapsedMs,
                    @IL_Now_FastestElapsedSec AS FastestElapsedSec,
                    JSON_QUERY(@IL_FastestJson) AS Fastest,
                    JSON_QUERY(@IL_NowJson) AS Now,
                    JSON_QUERY(@IL_AllTimeJson) AS AllTime,
                    @IL_GlobalAnsweredTotal AS GlobalAnsweredTotal,
                    @IL_GlobalCorrectTotal AS GlobalCorrectTotal,
                    @IL_GlobalCorrectPct AS GlobalCorrectPct,
                    JSON_QUERY(@IL_GlobalJson) AS [Global],
                    @IL_NextEventQuestionID AS NextEventQuestionID,
                    @IL_NextTypeCode AS NextTypeCode,
                    @IL_NextTypeLabel AS NextTypeLabel,
                    JSON_QUERY(@IL_NextJson) AS Next,
                    JSON_QUERY(@IL_ReactionSummaryJson) AS Reactions,
                    JSON_QUERY(@IL_TopReactionJson) AS TopReaction,
                    ISNULL(@IL_ComputedAtUtc, @Now) AS ComputedAtUtc,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            UPDATE [OP].[tblEventSettings]
            SET Screen = 'interlude', ScreenJson = @InterludeJson, UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
                UPDATE [OP].[DisplayCast] SET Face = 'interlude', PayloadJson = @InterludeJson, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            ELSE
                INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, 'interlude', @InterludeJson, @NextStateVersion, @Now);

            DECLARE @IL_OutPingObj NVARCHAR(MAX) = @InterludeJson;
            SET @IL_OutPingObj = JSON_MODIFY(@IL_OutPingObj, '$.Action', @Action);
            SET @IL_OutPingObj = JSON_MODIFY(@IL_OutPingObj, '$.EventID', @EventID);
            SET @IL_OutPingObj = JSON_MODIFY(@IL_OutPingObj, '$.Payload', JSON_QUERY(@InterludeJson));

            SET @OutPing = @IL_OutPingObj;
            END
        END
        ELSE IF @Action = N'Op.StartRound'
        BEGIN
            DECLARE @SR_RoundID INT = COALESCE(JSON_VALUE(@Json, '$.Payload.RoundID'), JSON_VALUE(@Json, '$.Payload.RoundId'));
            DECLARE @ActiveStatusID INT = (SELECT id FROM [OP].[tblRoundStatus] WHERE Code = 'active');

            IF EXISTS (SELECT 1 FROM [OP].[tblRound] WHERE EventID = @EventID AND RoundStatusID = @ActiveStatusID AND ActiveFlg = 1 AND id != @SR_RoundID)
            BEGIN
                THROW 50031, N'Már van aktív forduló!', 1;
            END

            UPDATE [OP].[tblRound] SET RoundStatusID = @ActiveStatusID, FocusedEventQuestionID = NULL WHERE id = @SR_RoundID AND EventID = @EventID;

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @SR_RoundID AS RoundID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @SR_RoundID AS RoundID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action IN (N'Op.StartQuestion', N'Op.StartExtraQuestion')
        BEGIN
            SET @CardEQID = COALESCE(
                CAST(JSON_VALUE(@Json, '$.Payload.EventQuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.QuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.ExtraQuestionId') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.ExtraQuestionID') AS INT)
            );

            DECLARE @SQ_StartRoundType VARCHAR(50), @SQ_QuestionType VARCHAR(50);
            SELECT @SQ_StartRoundType = rt.Code, @SQ_QuestionType = qt.Code
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
            JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            WHERE eq.id = @CardEQID;

            DECLARE @SQ_InitPaused BIT = CASE WHEN @SQ_QuestionType = 'no_options' OR ISNULL(@SQ_StartRoundType, 'main_quiz') = 'main_quiz' THEN 1 ELSE 0 END;
            DECLARE @SQ_InitAnswerUtc DATETIME2 = CASE WHEN @SQ_InitPaused = 0 THEN @NowUtc ELSE NULL END;

            UPDATE p
            SET p.ActiveFlg = 0
            FROM [OP].[tblPenalty] p
            JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
            WHERE p.EventID = @EventID AND pt.Code = 'mozaik_wrong' AND p.ActiveFlg = 1;

            UPDATE [OP].[tblEventQuestion]
            SET StatusCode = 'active',
                StartedAtUtc = @Now,
                AnswerStartedAtUtc = @SQ_InitAnswerUtc,
                StoppedAtUtc = NULL,
                ClockPaused = @SQ_InitPaused,
                ClockLeftMs = (TimeSec * 1000),
                MosaicTipEventUserID = NULL,
                MosaicTipTeamID = NULL
            WHERE id = @CardEQID AND EventID = @EventID;

            UPDATE [OP].[tblRound]
            SET FocusedEventQuestionID = @CardEQID
            WHERE id = (SELECT RoundID FROM [OP].[tblEventQuestion] WHERE id = @CardEQID) AND EventID = @EventID;

            UPDATE [OP].[tblEventSettings]
            SET AnswerStartedAtUtc = @SQ_InitAnswerUtc,
                Screen = 'question',
                UpdatedAtUtc = @Now
            WHERE EventID = @EventID;
        END
        ELSE IF @Action = N'Op.NextQuestion'
        BEGIN
            DECLARE @NQ_RoundID INT = COALESCE(JSON_VALUE(@Json, '$.Payload.RoundID'), JSON_VALUE(@Json, '$.Payload.RoundId'));

            IF EXISTS (SELECT 1 FROM [OP].[tblEventQuestion] WHERE RoundID = @NQ_RoundID AND StatusCode = 'active' AND ActiveFlg = 1)
            BEGIN
                THROW 50036, N'Előbb állítsd meg az aktuális kérdést!', 1;
            END

            SET @CardEQID = (SELECT TOP 1 id FROM [OP].[tblEventQuestion] WHERE RoundID = @NQ_RoundID AND StatusCode = 'pending' AND ActiveFlg = 1 ORDER BY SortIndex ASC);

            IF @CardEQID IS NOT NULL
            BEGIN
                DECLARE @NQ_RoundType VARCHAR(50), @NQ_QuestionType VARCHAR(50);
                SELECT @NQ_RoundType = rt.Code, @NQ_QuestionType = qt.Code
                FROM [OP].[tblEventQuestion] eq
                JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
                JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
                JOIN [OP].[tblRound] r ON eq.RoundID = r.id
                JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                WHERE eq.id = @CardEQID;

                DECLARE @NQ_InitPaused BIT = CASE WHEN @NQ_QuestionType = 'no_options' OR ISNULL(@NQ_RoundType, 'main_quiz') = 'main_quiz' THEN 1 ELSE 0 END;
                DECLARE @NQ_InitAnswerUtc DATETIME2 = CASE WHEN @NQ_InitPaused = 0 THEN @NowUtc ELSE NULL END;

                UPDATE p
                SET p.ActiveFlg = 0
                FROM [OP].[tblPenalty] p
                JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
                WHERE p.EventID = @EventID AND pt.Code = 'mozaik_wrong' AND p.ActiveFlg = 1;

                UPDATE [OP].[tblEventQuestion]
                SET StatusCode = 'active',
                    StartedAtUtc = @Now,
                    AnswerStartedAtUtc = @NQ_InitAnswerUtc,
                    StoppedAtUtc = NULL,
                    ClockPaused = @NQ_InitPaused,
                    ClockLeftMs = (TimeSec * 1000),
                    MosaicTipEventUserID = NULL,
                    MosaicTipTeamID = NULL
                WHERE id = @CardEQID AND EventID = @EventID;

                UPDATE [OP].[tblRound]
                SET FocusedEventQuestionID = @CardEQID
                WHERE id = @NQ_RoundID AND EventID = @EventID;

                UPDATE [OP].[tblEventSettings]
                SET AnswerStartedAtUtc = @NQ_InitAnswerUtc,
                    Screen = 'question',
                    UpdatedAtUtc = @Now
                WHERE EventID = @EventID;
            END
            ELSE
            BEGIN
                THROW 50037, N'A kérdéskör véget ért.', 1;
            END
        END
        ELSE IF @Action = N'Op.ReopenQuestion'
        BEGIN
            SET @CardEQID = COALESCE(
                CAST(JSON_VALUE(@Json, '$.Payload.EventQuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.QuestionID') AS INT)
            );
            DELETE FROM [OP].[tblAnswerItem] WHERE AnswerID IN (SELECT id FROM [OP].[tblAnswer] WHERE EventQuestionID = @CardEQID);
            DELETE FROM [OP].[tblAnswer] WHERE EventQuestionID = @CardEQID;
            DELETE FROM [OP].[tblQuestionScore] WHERE EventQuestionID = @CardEQID;
            DELETE FROM [OP].[tblShadowScore] WHERE EventQuestionID = @CardEQID;
            IF OBJECT_ID('[OP].[tblEventQuestionRecap]', 'U') IS NOT NULL
                DELETE FROM [OP].[tblEventQuestionRecap] WHERE EventQuestionID = @CardEQID;
            IF OBJECT_ID('[OP].[tblQuestionReaction]', 'U') IS NOT NULL
                DELETE FROM [OP].[tblQuestionReaction] WHERE EventQuestionID = @CardEQID;
            IF OBJECT_ID('[OP].[tblQuestionReactionLog]', 'U') IS NOT NULL
                DELETE FROM [OP].[tblQuestionReactionLog] WHERE EventQuestionID = @CardEQID;

            DECLARE @RQ_RoundType VARCHAR(50), @RQ_QuestionType VARCHAR(50);
            SELECT @RQ_RoundType = rt.Code, @RQ_QuestionType = qt.Code
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
            JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            WHERE eq.id = @CardEQID;

            DECLARE @RQ_InitPaused BIT = CASE WHEN @RQ_QuestionType = 'no_options' OR ISNULL(@RQ_RoundType, 'main_quiz') = 'main_quiz' THEN 1 ELSE 0 END;
            DECLARE @RQ_InitAnswerUtc DATETIME2 = CASE WHEN @RQ_InitPaused = 0 THEN @NowUtc ELSE NULL END;

            UPDATE p
            SET p.ActiveFlg = 0
            FROM [OP].[tblPenalty] p
            JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
            WHERE p.EventID = @EventID AND pt.Code = 'mozaik_wrong' AND p.ActiveFlg = 1;

            -- ReopenQuestion: nullázza az EQ statisztikákat és SyncFlg = 0 (tblQuestion érintetlen marad)
            UPDATE [OP].[tblEventQuestion]
            SET StatusCode = 'active',
                StartedAtUtc = @Now,
                AnswerStartedAtUtc = @RQ_InitAnswerUtc,
                StoppedAtUtc = NULL,
                ClockPaused = @RQ_InitPaused,
                ClockLeftMs = (TimeSec * 1000),
                MosaicTipEventUserID = NULL,
                MosaicTipTeamID = NULL,
                SubmittedTotal = 0,
                CorrectTotal = 0,
                ReactHeart = 0,
                ReactLaugh = 0,
                ReactFire = 0,
                ReactSad = 0,
                ReactPoop = 0,
                FastestElapsedSec = NULL,
                FastestNickname = NULL,
                FastestTeamName = NULL,
                SyncFlg = 0
            WHERE id = @CardEQID AND EventID = @EventID;

            UPDATE [OP].[tblRound]
            SET FocusedEventQuestionID = @CardEQID
            WHERE id = (SELECT RoundID FROM [OP].[tblEventQuestion] WHERE id = @CardEQID) AND EventID = @EventID;

            UPDATE [OP].[tblEventSettings]
            SET AnswerStartedAtUtc = @RQ_InitAnswerUtc,
                Screen = 'question',
                UpdatedAtUtc = @Now
            WHERE EventID = @EventID;
        END
        ELSE IF @Action = N'Op.StartClock'
        BEGIN
            DECLARE @SC_EventQuestionID INT = COALESCE(
                CAST(JSON_VALUE(@Json, '$.Payload.EventQuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.EventQuestionId') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.QuestionID') AS INT)
            );
            IF @SC_EventQuestionID IS NULL
            BEGIN
                SELECT TOP 1 @SC_EventQuestionID = eq.id
                FROM [OP].[tblEventQuestion] eq
                WHERE eq.EventID = @EventID AND eq.StatusCode = 'active' AND eq.ActiveFlg = 1
                ORDER BY eq.StartedAtUtc DESC, eq.id DESC;
            END

            -- §5.3: AnswerStartedAtUtc = most, ClockPaused = 0, StateVersion++
            UPDATE [OP].[tblEventQuestion]
            SET AnswerStartedAtUtc = @NowUtc,
                ClockPaused = 0,
                ClockLeftMs = NULL
            WHERE id = @SC_EventQuestionID AND EventID = @EventID;

            UPDATE [OP].[tblEventSettings]
            SET AnswerStartedAtUtc = @NowUtc,
                Screen = 'question',
                UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            DECLARE @SC_TimeSec INT, @SC_RoundID INT, @SC_StartedAt DATETIMEOFFSET;
            SELECT @SC_TimeSec = TimeSec, @SC_RoundID = RoundID, @SC_StartedAt = TODATETIMEOFFSET(StartedAtUtc, 0)
            FROM [OP].[tblEventQuestion]
            WHERE id = @SC_EventQuestionID;

            DECLARE @SC_MaxMs INT = CASE WHEN ISNULL(@SC_TimeSec, 0) > 0 THEN @SC_TimeSec * 1000 ELSE 0 END;
            DECLARE @SC_RemainingMs INT = @SC_MaxMs;

            DECLARE @SC_InnerJson NVARCHAR(MAX) = (
                SELECT
                    @SC_EventQuestionID AS EventQuestionID,
                    @SC_EventQuestionID AS ActiveEventQuestionID,
                    @SC_RoundID AS RoundID,
                    'question' AS Screen,
                    'active' AS QuestionStatus,
                    @SC_StartedAt AS StartedAtUtc,
                    @Now AS AnswerStartedAtUtc,
                    @SC_TimeSec AS TimeSec,
                    CAST(0 AS BIT) AS ClockPaused,
                    CAST(0 AS BIT) AS Hold,
                    CAST(0 AS BIT) AS ClockHold,
                    @SC_RemainingMs AS RemainingMs,
                    @SC_RemainingMs AS ClockLeftMs,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @SC_EventQuestionID AS EventQuestionID,
                    @SC_EventQuestionID AS ActiveEventQuestionID,
                    @SC_RoundID AS RoundID,
                    'question' AS Screen,
                    'active' AS QuestionStatus,
                    @SC_StartedAt AS StartedAtUtc,
                    @Now AS AnswerStartedAtUtc,
                    @SC_TimeSec AS TimeSec,
                    CAST(0 AS BIT) AS ClockPaused,
                    CAST(0 AS BIT) AS Hold,
                    CAST(0 AS BIT) AS ClockHold,
                    @SC_RemainingMs AS RemainingMs,
                    @SC_RemainingMs AS ClockLeftMs,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@SC_InnerJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action IN (N'Op.PauseClock', N'Op.PauseQuestion')
        BEGIN
            DECLARE @PQ_EQID INT = COALESCE(
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.EventQuestionID') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.QuestionID') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.QuestionId') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.ExtraQuestionID') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.ExtraQuestionId') AS INT)
            );
            IF @PQ_EQID IS NULL
            BEGIN
                SELECT TOP 1 @PQ_EQID = id FROM [OP].[tblEventQuestion] WHERE EventID = @EventID AND StatusCode = 'active' AND ActiveFlg = 1 ORDER BY id DESC;
            END

            DECLARE @PQ_Hold BIT = ISNULL(
                TRY_CAST(COALESCE(JSON_VALUE(@Json, '$.Payload.Hold'), JSON_VALUE(@Json, '$.Payload.ClockHold')) AS BIT),
                1
            );
            DECLARE @PQ_LeftMs INT = COALESCE(
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.RemainingMs') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.ClockLeftMs') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.LeftMs') AS INT)
            );

            DECLARE @PQ_TimeSec INT = 0,
                    @PQ_DbAnswerStartedAtUtc DATETIME2 = NULL,
                    @PQ_DbClockLeftMs INT = NULL,
                    @PQ_DbClockPaused BIT = 0;

            SELECT
                @PQ_TimeSec = ISNULL(TimeSec, 0),
                @PQ_DbAnswerStartedAtUtc = AnswerStartedAtUtc,
                @PQ_DbClockLeftMs = ClockLeftMs,
                @PQ_DbClockPaused = ISNULL(ClockPaused, 0)
            FROM [OP].[tblEventQuestion]
            WHERE id = @PQ_EQID AND EventID = @EventID AND StatusCode = 'active' AND ActiveFlg = 1;

            IF @@ROWCOUNT = 0
            BEGIN
                THROW 50030, N'A kérdés nem aktív.', 1;
            END

            DECLARE @PQ_MaxMs INT = CASE WHEN @PQ_TimeSec > 0 THEN @PQ_TimeSec * 1000 ELSE 0 END;
            DECLARE @PQ_RawRemaining BIGINT = CASE
                WHEN @PQ_LeftMs IS NOT NULL THEN CAST(@PQ_LeftMs AS BIGINT)
                WHEN @PQ_DbClockPaused = 1 AND @PQ_DbClockLeftMs IS NOT NULL THEN CAST(@PQ_DbClockLeftMs AS BIGINT)
                WHEN @PQ_DbAnswerStartedAtUtc IS NOT NULL THEN CAST(@PQ_MaxMs AS BIGINT) - DATEDIFF_BIG(MILLISECOND, @PQ_DbAnswerStartedAtUtc, @NowUtc)
                WHEN @PQ_DbClockLeftMs IS NOT NULL THEN CAST(@PQ_DbClockLeftMs AS BIGINT)
                ELSE CAST(@PQ_MaxMs AS BIGINT)
            END;

            DECLARE @PQ_RemainingMs INT = CASE
                WHEN @PQ_RawRemaining < 0 THEN 0
                WHEN @PQ_RawRemaining > @PQ_MaxMs THEN @PQ_MaxMs
                ELSE CAST(@PQ_RawRemaining AS INT)
            END;

            DECLARE @PQ_AnswerStartedAt DATETIMEOFFSET;

            IF @PQ_Hold = 1
            BEGIN
                UPDATE [OP].[tblEventQuestion]
                SET ClockPaused = 1, ClockLeftMs = @PQ_RemainingMs
                WHERE id = @PQ_EQID AND EventID = @EventID;

                SET @PQ_AnswerStartedAt = CASE
                    WHEN @PQ_DbAnswerStartedAtUtc IS NOT NULL THEN TODATETIMEOFFSET(@PQ_DbAnswerStartedAtUtc, 0)
                    ELSE NULL
                END;
            END
            ELSE
            BEGIN
                DECLARE @PQ_ElapsedMs INT = @PQ_MaxMs - @PQ_RemainingMs;
                DECLARE @PQ_NewAnswerStartedUtc DATETIME2 = DATEADD(MILLISECOND, -@PQ_ElapsedMs, @NowUtc);
                SET @PQ_AnswerStartedAt = TODATETIMEOFFSET(@PQ_NewAnswerStartedUtc, 0);

                DECLARE @PQ_RawAfterResume BIGINT = CAST(@PQ_MaxMs AS BIGINT) - DATEDIFF_BIG(MILLISECOND, @PQ_NewAnswerStartedUtc, @NowUtc);
                SET @PQ_RemainingMs = CASE
                    WHEN @PQ_RawAfterResume < 0 THEN 0
                    WHEN @PQ_RawAfterResume > @PQ_MaxMs THEN @PQ_MaxMs
                    ELSE CAST(@PQ_RawAfterResume AS INT)
                END;

                UPDATE [OP].[tblEventQuestion]
                SET ClockPaused = 0, ClockLeftMs = NULL, AnswerStartedAtUtc = @PQ_NewAnswerStartedUtc
                WHERE id = @PQ_EQID AND EventID = @EventID;

                UPDATE [OP].[tblEventSettings]
                SET AnswerStartedAtUtc = @PQ_NewAnswerStartedUtc, UpdatedAtUtc = @Now
                WHERE EventID = @EventID;
            END

            DECLARE @PQ_InnerJson NVARCHAR(MAX) = (
                SELECT
                    @PQ_EQID AS EventQuestionID,
                    @PQ_Hold AS Hold,
                    @PQ_Hold AS ClockHold,
                    @PQ_Hold AS ClockPaused,
                    @PQ_RemainingMs AS RemainingMs,
                    @PQ_RemainingMs AS ClockLeftMs,
                    @PQ_AnswerStartedAt AS AnswerStartedAtUtc,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @PQ_EQID AS EventQuestionID,
                    @PQ_Hold AS Hold,
                    @PQ_Hold AS ClockHold,
                    @PQ_Hold AS ClockPaused,
                    @PQ_RemainingMs AS RemainingMs,
                    @PQ_RemainingMs AS ClockLeftMs,
                    @PQ_AnswerStartedAt AS AnswerStartedAtUtc,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@PQ_InnerJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action IN (N'Op.StopQuestion', N'Op.StopExtraQuestion')
        BEGIN
            DECLARE @StopEventQuestionID INT = COALESCE(
                CAST(JSON_VALUE(@Json, '$.Payload.EventQuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.QuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.ExtraQuestionId') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.ExtraQuestionID') AS INT)
            );
            UPDATE [OP].[tblEventQuestion]
            SET StatusCode = 'stopped',
                StoppedAtUtc = @Now,
                ClockPaused = 0,
                ClockLeftMs = 0,
                MosaicTipEventUserID = NULL,
                MosaicTipTeamID = NULL
            WHERE id = @StopEventQuestionID AND EventID = @EventID;

            UPDATE p
            SET p.ActiveFlg = 0
            FROM [OP].[tblPenalty] p
            JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
            WHERE p.EventID = @EventID AND pt.Code = 'mozaik_wrong' AND p.ActiveFlg = 1;

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID AND ISJSON(PayloadJson) = 1)
            BEGIN
                UPDATE [OP].[DisplayCast]
                SET PayloadJson = JSON_MODIFY(
                        JSON_MODIFY(
                            JSON_MODIFY(
                                JSON_MODIFY(
                                    JSON_MODIFY(
                                        JSON_MODIFY(
                                            JSON_MODIFY(PayloadJson, '$.MosaicTipName', N''),
                                            '$.MosaicTipTeam', N''
                                        ),
                                        '$.TipName', NULL
                                    ),
                                    '$.TipTeam', NULL
                                ),
                                '$.ClockPhase', N'done'
                            ),
                            '$.ClockHold', CAST(0 AS BIT)
                        ),
                        '$.MosaicOutTeamIds', JSON_QUERY('[]')
                    ),
                    StateVersion = @NextStateVersion,
                    UpdatedAtUtc = @Now
                WHERE EventID = @EventID AND ISJSON(PayloadJson) = 1;
            END

            DECLARE @TimeSec INT, @StartedAtUtc DATETIMEOFFSET, @TypeCode NVARCHAR(16), @SQ_RoundID INT, @SQ_SortIndex INT, @RawsMode VARCHAR(20), @FGivenMode VARCHAR(20), @FPointMode VARCHAR(20), @RoundTypeID INT, @SQ_RoundTypeCode NVARCHAR(50);

            SELECT @TimeSec = eq.TimeSec, @StartedAtUtc = eq.StartedAtUtc, @TypeCode = qt.Code, @SQ_RoundID = r.id, @SQ_SortIndex = eq.SortIndex,
                   @RawsMode = rt.RawsMode, @FGivenMode = rt.FGivenMode, @FPointMode = rt.FPointMode, @RoundTypeID = rt.id,
                   @SQ_RoundTypeCode = LOWER(LTRIM(RTRIM(rt.Code)))
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
            JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            WHERE eq.id = @StopEventQuestionID;

            SELECT a.EventUserID, tm.TeamID, a.id AS AnswerID, a.ReceivedAtUtc,
                   CASE WHEN ISNULL(a.Ratio, 0.0) < 0.0 THEN 0.0 WHEN ISNULL(a.Ratio, 0.0) > 1.0 THEN 1.0 ELSE ISNULL(a.Ratio, 0.0) END AS Ratio,
                   ISNULL(a.ElapsedMs, 0) AS ElapsedMs,
                   ISNULL(a.CorrectFlg, 0) AS CorrectFlg
            INTO #LatestAnswers
            FROM (SELECT EventUserID, MAX(id) AS id FROM [OP].[tblAnswer] WHERE EventQuestionID = @StopEventQuestionID AND ActiveFlg = 1 GROUP BY EventUserID) latest
            JOIN [OP].[tblAnswer] a ON latest.id = a.id
            LEFT JOIN [OP].[tblTeamMember] tm ON a.EventUserID = tm.EventUserID AND tm.ActiveFlg = 1;

            IF @TypeCode != 'no_options' AND @RawsMode = 'team'
            BEGIN
                DECLARE @P_alap DECIMAL(12,4) = CASE @TypeCode WHEN 'single' THEN 80 WHEN 'multi' THEN 90 WHEN 'order' THEN 100 WHEN 'match' THEN 100 WHEN 'category' THEN 110 WHEN 'freetext' THEN 120 ELSE 80 END;

                DELETE FROM [OP].[tblShadowScore] WHERE EventQuestionID = @StopEventQuestionID;
                INSERT INTO [OP].[tblShadowScore] (EventQuestionID, EventUserID, S)
                SELECT @StopEventQuestionID, EventUserID,
                    @P_alap * Ratio * (1.0 + 0.3 * (
                        CASE WHEN @TimeSec <= 0 THEN 0
                             WHEN ElapsedMs < 0 THEN 0
                             WHEN ElapsedMs > (@TimeSec * 1000.0) THEN 0
                             ELSE CAST((@TimeSec * 1000.0) - ElapsedMs AS DECIMAL(10,4)) / (@TimeSec * 1000.0)
                        END))
                FROM #LatestAnswers;

                SELECT TeamID,
                       SUM(CASE WHEN CorrectFlg = 1 AND Ratio >= 1.0 THEN 1 ELSE 0 END) AS C,
                       SUM(CASE WHEN Ratio = 0.0 THEN 1 ELSE 0 END) AS W,
                       MIN(CASE WHEN CorrectFlg = 1 AND Ratio >= 1.0 AND ElapsedMs >= 0 THEN (ElapsedMs / 1000.0) ELSE NULL END) AS FastestCorrectSec
                INTO #TeamStats
                FROM #LatestAnswers
                WHERE TeamID IS NOT NULL
                GROUP BY TeamID;

                DELETE FROM [OP].[tblQuestionScore] WHERE EventQuestionID = @StopEventQuestionID;
                INSERT INTO [OP].[tblQuestionScore] (EventQuestionID, TeamID, RawS, C, W, SpeedT)
                SELECT @StopEventQuestionID, t.id,
                    CASE WHEN ISNULL(ts.C, 0) = 0 THEN 0.0
                    ELSE @P_alap
                        * (1.0 + 0.3 * (
                             CASE WHEN @TimeSec <= 0 THEN 0
                                  WHEN ts.FastestCorrectSec IS NULL THEN 0
                                  WHEN ts.FastestCorrectSec < 0 THEN 0
                                  WHEN ts.FastestCorrectSec > @TimeSec THEN 0
                                  ELSE CAST(@TimeSec - ts.FastestCorrectSec AS DECIMAL(10,4)) / @TimeSec
                             END))
                        * (1.0 + 0.5 * (CAST(ts.C AS DECIMAL(10,4)) / (ts.C + ts.W)))
                    END,
                    ISNULL(ts.C, 0), ISNULL(ts.W, 0), ISNULL(ts.FastestCorrectSec, 999.0)
                FROM [OP].[tblTeam] t
                LEFT JOIN #TeamStats ts ON t.id = ts.TeamID
                WHERE t.EventID = @EventID AND t.ActiveFlg = 1;
            END
            ELSE IF @TypeCode != 'no_options' AND @RawsMode = 'fastest'
            BEGIN
                SELECT
                    TeamID,
                    MIN(CASE WHEN ElapsedMs < 0 THEN ISNULL(@TimeSec, 0) * 1000 ELSE ElapsedMs END) AS MinElapsedMs,
                    MAX(Ratio * (100000.0 - CASE WHEN ElapsedMs < 0 THEN 99999 WHEN ElapsedMs > 99999 THEN 99999 ELSE ElapsedMs END)) AS BestRawS
                INTO #FastestTeams
                FROM #LatestAnswers
                WHERE TeamID IS NOT NULL AND Ratio > 0
                GROUP BY TeamID;

                DELETE FROM [OP].[tblQuestionScore] WHERE EventQuestionID = @StopEventQuestionID;
                INSERT INTO [OP].[tblQuestionScore] (EventQuestionID, TeamID, RawS, C, W, SpeedT)
                SELECT @StopEventQuestionID, TeamID, BestRawS, 1, 0, (MinElapsedMs / 1000.0)
                FROM #FastestTeams;
            END

            IF @TypeCode != 'no_options' AND @FGivenMode = 'after_question' AND @FPointMode = 'fixed'
            BEGIN
                SELECT TeamID, RawS, ROW_NUMBER() OVER (ORDER BY RawS DESC) AS Rnk
                INTO #QuestionWinners
                FROM [OP].[tblQuestionScore]
                WHERE EventQuestionID = @StopEventQuestionID AND RawS > 0;

                MERGE INTO [OP].[tblRoundScore] AS target
                USING (
                    SELECT qw.TeamID, qw.RawS, f.Points
                    FROM #QuestionWinners qw
                    JOIN [OP].[tblRoundTypeFixedPoints] f ON f.RoundTypeID = @RoundTypeID AND f.RankPlace = qw.Rnk
                ) AS source
                ON target.RoundID = @SQ_RoundID AND target.TeamID = source.TeamID
                WHEN MATCHED THEN
                    UPDATE SET F = target.F + source.Points, RawSSum = target.RawSSum + source.RawS
                WHEN NOT MATCHED THEN
                    INSERT (RoundID, TeamID, RawSSum, Place, F)
                    VALUES (@SQ_RoundID, source.TeamID, source.RawS, 1, source.Points);

                ;WITH RankedDuel AS (
                    SELECT Place, RANK() OVER (ORDER BY F DESC, RawSSum DESC) AS NewPlace
                    FROM [OP].[tblRoundScore]
                    WHERE RoundID = @SQ_RoundID
                )
                UPDATE RankedDuel
                SET Place = NewPlace;
            END

            -- Ensure OP.tblEventQuestion EVENT/NOW stats are current (only normal main_quiz non-no_options questions)
            DECLARE @EQStat_SubmittedTotal INT = ISNULL((SELECT COUNT(DISTINCT EventUserID) FROM #LatestAnswers), 0);
            DECLARE @EQStat_CorrectTotal INT = ISNULL((SELECT COUNT(DISTINCT EventUserID) FROM #LatestAnswers WHERE CorrectFlg = 1 AND Ratio >= 1.0), 0);
            DECLARE @EQStat_FastestEventUserID BIGINT = NULL,
                    @EQStat_FastestNickname NVARCHAR(200) = NULL,
                    @EQStat_FastestTeamName NVARCHAR(200) = NULL,
                    @EQStat_FastestElapsedMs INT = NULL,
                    @EQStat_FastestElapsedSec DECIMAL(8,3) = NULL;

            SELECT TOP 1
                @EQStat_FastestEventUserID = la.EventUserID,
                @EQStat_FastestNickname = COALESCE(
                    NULLIF(LTRIM(RTRIM(u.Nickname)), N''),
                    NULLIF(LTRIM(RTRIM(CONCAT(ISNULL(u.FirstName, N''), N' ', ISNULL(u.LastName, N'')))), N'')
                ),
                @EQStat_FastestTeamName = k.Name,
                @EQStat_FastestElapsedMs = la.ElapsedMs,
                @EQStat_FastestElapsedSec = CAST(la.ElapsedMs AS DECIMAL(8,3)) / 1000.0
            FROM #LatestAnswers la
            LEFT JOIN [EJ].[tblEventUser] eu ON eu.id = la.EventUserID
            LEFT JOIN [EJ].[tblUser] u ON u.id = eu.UserID
            LEFT JOIN [OP].[tblTeam] t ON t.id = la.TeamID AND t.EventID = @EventID AND t.ActiveFlg = 1
            LEFT JOIN [OP].[tblKabala] k ON k.id = t.KabalaID
            WHERE la.CorrectFlg = 1 AND la.Ratio >= 1.0 AND la.ElapsedMs >= 0
            ORDER BY la.ElapsedMs ASC, la.ReceivedAtUtc ASC, la.AnswerID ASC;

            IF @Action = N'Op.StopQuestion'
               AND LOWER(LTRIM(RTRIM(ISNULL(@TypeCode, N'')))) != N'no_options'
               AND ISNULL(@SQ_RoundTypeCode, N'') = N'main_quiz'
            BEGIN
                DECLARE @EQStat_HasReactLog BIT = 0,
                        @EQStat_ReactHeart INT = 0,
                        @EQStat_ReactLaugh INT = 0,
                        @EQStat_ReactFire INT = 0,
                        @EQStat_ReactSad INT = 0,
                        @EQStat_ReactPoop INT = 0;

                IF OBJECT_ID('[OP].[tblQuestionReactionLog]', 'U') IS NOT NULL
                BEGIN
                    SELECT
                        @EQStat_HasReactLog = CASE WHEN COUNT(*) > 0 THEN 1 ELSE 0 END,
                        @EQStat_ReactHeart  = ISNULL(SUM(CASE WHEN ReactionKey = N'heart' THEN 1 ELSE 0 END), 0),
                        @EQStat_ReactLaugh  = ISNULL(SUM(CASE WHEN ReactionKey = N'laugh' THEN 1 ELSE 0 END), 0),
                        @EQStat_ReactFire   = ISNULL(SUM(CASE WHEN ReactionKey = N'fire'  THEN 1 ELSE 0 END), 0),
                        @EQStat_ReactSad    = ISNULL(SUM(CASE WHEN ReactionKey = N'sad'   THEN 1 ELSE 0 END), 0),
                        @EQStat_ReactPoop   = ISNULL(SUM(CASE WHEN ReactionKey = N'poop'  THEN 1 ELSE 0 END), 0)
                    FROM [OP].[tblQuestionReactionLog]
                    WHERE EventQuestionID = @StopEventQuestionID;
                END

                UPDATE [OP].[tblEventQuestion]
                SET SubmittedTotal    = @EQStat_SubmittedTotal,
                    CorrectTotal      = @EQStat_CorrectTotal,
                    FastestElapsedSec = @EQStat_FastestElapsedSec,
                    FastestNickname   = @EQStat_FastestNickname,
                    FastestTeamName   = @EQStat_FastestTeamName,
                    ReactHeart        = CASE WHEN @EQStat_HasReactLog = 1 THEN @EQStat_ReactHeart ELSE ISNULL(ReactHeart, 0) END,
                    ReactLaugh        = CASE WHEN @EQStat_HasReactLog = 1 THEN @EQStat_ReactLaugh ELSE ISNULL(ReactLaugh, 0) END,
                    ReactFire         = CASE WHEN @EQStat_HasReactLog = 1 THEN @EQStat_ReactFire  ELSE ISNULL(ReactFire,  0) END,
                    ReactSad          = CASE WHEN @EQStat_HasReactLog = 1 THEN @EQStat_ReactSad   ELSE ISNULL(ReactSad,   0) END,
                    ReactPoop         = CASE WHEN @EQStat_HasReactLog = 1 THEN @EQStat_ReactPoop  ELSE ISNULL(ReactPoop,  0) END
                WHERE id = @StopEventQuestionID AND EventID = @EventID;
            END

            -- Question recap snapshot (nem vált interlude képernyőre és nem küld interlude pinget)
            IF OBJECT_ID('[OP].[tblEventQuestionRecap]', 'U') IS NOT NULL
            BEGIN
                DECLARE @Recap_AnsweredCount INT = @EQStat_SubmittedTotal;
                DECLARE @Recap_CorrectCount INT = @EQStat_CorrectTotal;
                DECLARE @Recap_RosterCount INT = ISNULL((
                    SELECT COUNT(DISTINCT tm.EventUserID)
                    FROM [OP].[tblTeamMember] tm
                    JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
                    WHERE t.EventID = @EventID AND t.ActiveFlg = 1 AND tm.ActiveFlg = 1
                ), 0);

                DECLARE @Recap_FastestEventUserID BIGINT = @EQStat_FastestEventUserID,
                        @Recap_FastestNickname NVARCHAR(200) = @EQStat_FastestNickname,
                        @Recap_FastestTeamName NVARCHAR(200) = @EQStat_FastestTeamName,
                        @Recap_FastestElapsedMs INT = @EQStat_FastestElapsedMs;

                DECLARE @Recap_GlobalAnsweredTotal INT = 0,
                        @Recap_GlobalCorrectTotal INT = 0,
                        @Recap_GlobalCorrectPct DECIMAL(5,2) = 0.00;

                ;WITH StoppedAnswerableQuestions AS (
                    SELECT eqG.id AS EventQuestionID
                    FROM [OP].[tblEventQuestion] eqG
                    JOIN [OP].[tblQuestion] qG ON eqG.QuestionID = qG.id
                    JOIN [OP].[tblQuestionType] qtG ON qG.QuestionTypeID = qtG.id
                    WHERE eqG.EventID = @EventID
                      AND eqG.ActiveFlg = 1
                      AND eqG.StatusCode = 'stopped'
                      AND qtG.Code != 'no_options'
                ),
                LatestEventAnswers AS (
                    SELECT
                        aG.EventQuestionID,
                        aG.EventUserID,
                        ISNULL(aG.CorrectFlg, 0) AS CorrectFlg,
                        ISNULL(aG.Ratio, 0.0) AS Ratio,
                        ROW_NUMBER() OVER (PARTITION BY aG.EventQuestionID, aG.EventUserID ORDER BY aG.id DESC) AS rn
                    FROM [OP].[tblAnswer] aG
                    JOIN StoppedAnswerableQuestions saq ON saq.EventQuestionID = aG.EventQuestionID
                    WHERE aG.ActiveFlg = 1
                )
                SELECT
                    @Recap_GlobalAnsweredTotal = COUNT(*),
                    @Recap_GlobalCorrectTotal = ISNULL(SUM(CASE WHEN CorrectFlg = 1 AND Ratio >= 1.0 THEN 1 ELSE 0 END), 0)
                FROM LatestEventAnswers
                WHERE rn = 1;

                SET @Recap_GlobalCorrectPct = CASE
                    WHEN @Recap_GlobalAnsweredTotal > 0
                    THEN CAST(ROUND(CAST(@Recap_GlobalCorrectTotal AS DECIMAL(12,4)) * 100.0 / CAST(@Recap_GlobalAnsweredTotal AS DECIMAL(12,4)), 2) AS DECIMAL(5,2))
                    ELSE CAST(0.00 AS DECIMAL(5,2))
                END;

                DECLARE @Recap_NextEventQuestionID INT = NULL,
                        @Recap_NextTypeCode NVARCHAR(32) = NULL,
                        @Recap_NextTypeLabel NVARCHAR(100) = NULL;

                SELECT TOP 1
                    @Recap_NextEventQuestionID = eqN.id,
                    @Recap_NextTypeCode = qtN.Code,
                    @Recap_NextTypeLabel = qtN.Name
                FROM [OP].[tblEventQuestion] eqN
                JOIN [OP].[tblQuestion] qN ON eqN.QuestionID = qN.id
                JOIN [OP].[tblQuestionType] qtN ON qN.QuestionTypeID = qtN.id
                WHERE eqN.EventID = @EventID
                  AND eqN.RoundID = @SQ_RoundID
                  AND eqN.ActiveFlg = 1
                  AND eqN.id != @StopEventQuestionID
                  AND eqN.StatusCode IN ('pending', 'active')
                ORDER BY
                    CASE WHEN eqN.SortIndex > ISNULL(@SQ_SortIndex, 0) THEN 0 ELSE 1 END,
                    eqN.SortIndex ASC,
                    eqN.id ASC;

                DECLARE @Recap_ReactionSummaryJson NVARCHAR(MAX) = ISNULL((
                    SELECT rItem.Glyph AS Glyph, rItem.[Count] AS [Count]
                    FROM [OP].[tblEventQuestion] eqR
                    CROSS APPLY (VALUES
                        (1, NCHAR(0x2764) + NCHAR(0xFE0F), ISNULL(eqR.ReactHeart, 0)),
                        (2, NCHAR(0xD83D) + NCHAR(0xDE02), ISNULL(eqR.ReactLaugh, 0)),
                        (3, NCHAR(0xD83D) + NCHAR(0xDD25), ISNULL(eqR.ReactFire,  0)),
                        (4, NCHAR(0xD83D) + NCHAR(0xDE22), ISNULL(eqR.ReactSad,   0)),
                        (5, NCHAR(0xD83D) + NCHAR(0xDCA9), ISNULL(eqR.ReactPoop,  0))
                    ) AS rItem(SortOrd, Glyph, [Count])
                    WHERE eqR.id = @StopEventQuestionID
                      AND eqR.EventID = @EventID
                      AND rItem.[Count] > 0
                    ORDER BY rItem.[Count] DESC, rItem.SortOrd ASC
                    FOR JSON PATH
                ), N'[]');

                MERGE INTO [OP].[tblEventQuestionRecap] WITH (HOLDLOCK) AS target
                USING (SELECT @StopEventQuestionID AS EventQuestionID) AS source
                ON target.EventQuestionID = source.EventQuestionID
                WHEN MATCHED THEN
                    UPDATE SET
                        EventID             = @EventID,
                        AnsweredCount       = @Recap_AnsweredCount,
                        CorrectCount        = @Recap_CorrectCount,
                        RosterCount         = @Recap_RosterCount,
                        FastestEventUserID  = @Recap_FastestEventUserID,
                        FastestNickname     = @Recap_FastestNickname,
                        FastestTeamName     = @Recap_FastestTeamName,
                        FastestElapsedMs    = @Recap_FastestElapsedMs,
                        GlobalAnsweredTotal = @Recap_GlobalAnsweredTotal,
                        GlobalCorrectTotal  = @Recap_GlobalCorrectTotal,
                        GlobalCorrectPct    = @Recap_GlobalCorrectPct,
                        NextEventQuestionID = @Recap_NextEventQuestionID,
                        NextTypeCode        = @Recap_NextTypeCode,
                        NextTypeLabel       = @Recap_NextTypeLabel,
                        ReactionSummaryJson = @Recap_ReactionSummaryJson,
                        ComputedAtUtc       = @Now,
                        StateVersion        = @NextStateVersion
                WHEN NOT MATCHED THEN
                    INSERT (
                        EventQuestionID, EventID, AnsweredCount, CorrectCount, RosterCount,
                        FastestEventUserID, FastestNickname, FastestTeamName, FastestElapsedMs,
                        GlobalAnsweredTotal, GlobalCorrectTotal, GlobalCorrectPct,
                        NextEventQuestionID, NextTypeCode, NextTypeLabel,
                        ReactionSummaryJson, ComputedAtUtc, StateVersion
                    )
                    VALUES (
                        @StopEventQuestionID, @EventID, @Recap_AnsweredCount, @Recap_CorrectCount, @Recap_RosterCount,
                        @Recap_FastestEventUserID, @Recap_FastestNickname, @Recap_FastestTeamName, @Recap_FastestElapsedMs,
                        @Recap_GlobalAnsweredTotal, @Recap_GlobalCorrectTotal, @Recap_GlobalCorrectPct,
                        @Recap_NextEventQuestionID, @Recap_NextTypeCode, @Recap_NextTypeLabel,
                        @Recap_ReactionSummaryJson, @Now, @NextStateVersion
                    );
            END

            DECLARE @StInnerJson NVARCHAR(MAX) = (
                SELECT
                    @StopEventQuestionID AS EventQuestionID,
                    @StopEventQuestionID AS ActiveEventQuestionID,
                    @SQ_RoundID AS RoundID,
                    'question' AS Screen,
                    'stopped' AS QuestionStatus,
                    @Now AS StoppedAtUtc,
                    CAST(0 AS BIT) AS ClockPaused,
                    0 AS ClockLeftMs,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @StopEventQuestionID AS EventQuestionID,
                    @StopEventQuestionID AS ActiveEventQuestionID,
                    @SQ_RoundID AS RoundID,
                    'question' AS Screen,
                    'stopped' AS QuestionStatus,
                    @Now AS StoppedAtUtc,
                    CAST(0 AS BIT) AS ClockPaused,
                    0 AS ClockLeftMs,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@StInnerJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.CloseRound'
        BEGIN
            DECLARE @CR_RoundID INT = COALESCE(JSON_VALUE(@Json, '$.Payload.RoundID'), JSON_VALUE(@Json, '$.Payload.RoundId'));

            IF EXISTS (SELECT 1 FROM [OP].[tblEventQuestion] WHERE RoundID = @CR_RoundID AND StatusCode != 'stopped' AND ActiveFlg = 1)
            BEGIN
                THROW 50035, N'Még van nyitott vagy indítatlan kérdés a fordulóban!', 1;
            END

            DECLARE @CR_FGivenMode VARCHAR(20), @CR_FPointMode VARCHAR(20), @CR_RoundTypeID INT;
            SELECT @CR_FGivenMode = rt.FGivenMode, @CR_FPointMode = rt.FPointMode, @CR_RoundTypeID = rt.id
            FROM [OP].[tblRound] r JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id WHERE r.id = @CR_RoundID;

            IF @CR_FGivenMode = 'after_round'
            BEGIN
                -- Az F pontot csak azok a csapatok kapják / azokhoz mérjük, ahol legalább egy játékos
                -- beküldött választ a forduló valamelyik kérdésére. A többi csapat F = 0 és a rangsor végén áll.
                SELECT DISTINCT tm.TeamID
                INTO #CR_Participants
                FROM [OP].[tblAnswer] a
                JOIN [OP].[tblEventQuestion] eqP ON a.EventQuestionID = eqP.id AND eqP.RoundID = @CR_RoundID AND eqP.ActiveFlg = 1
                JOIN [OP].[tblTeamMember] tm ON a.EventUserID = tm.EventUserID AND tm.ActiveFlg = 1
                JOIN [OP].[tblTeam] tp ON tp.id = tm.TeamID AND tp.EventID = @EventID AND tp.ActiveFlg = 1
                WHERE a.ActiveFlg = 1;

                DECLARE @N INT = (SELECT COUNT(*) FROM #CR_Participants);
                IF @N = 0 SET @N = 1;

                SELECT t.id AS TeamID,
                       ISNULL(SUM(qs.RawS), 0) AS RawSSum,
                       CAST(CASE WHEN p.TeamID IS NULL THEN 0 ELSE 1 END AS BIT) AS Participated
                INTO #CR_TeamBase
                FROM [OP].[tblTeam] t
                LEFT JOIN #CR_Participants p ON p.TeamID = t.id
                LEFT JOIN [OP].[tblQuestionScore] qs ON t.id = qs.TeamID AND qs.EventQuestionID IN (SELECT id FROM [OP].[tblEventQuestion] WHERE RoundID = @CR_RoundID AND ActiveFlg = 1)
                WHERE t.EventID = @EventID AND t.ActiveFlg = 1
                GROUP BY t.id, p.TeamID;

                SELECT TeamID, RawSSum, Participated,
                       CASE WHEN Participated = 1
                            THEN RANK() OVER (PARTITION BY Participated ORDER BY RawSSum DESC)
                            ELSE @N + 1 END AS Place
                INTO #CR_TeamScores
                FROM #CR_TeamBase;

                DELETE FROM [OP].[tblRoundScore] WHERE RoundID = @CR_RoundID;

                IF @CR_FPointMode = 'dynamic'
                BEGIN
                    DECLARE @P_max FLOAT = 100.0;
                    DECLARE @P_min FLOAT = CASE WHEN @N <= 5 THEN 50.0 WHEN @N <= 10 THEN 40.0 WHEN @N <= 20 THEN 30.0 ELSE 20.0 END;

                    INSERT INTO [OP].[tblRoundScore] (RoundID, TeamID, RawSSum, Place, F)
                    SELECT @CR_RoundID, TeamID, RawSSum, Place,
                        CASE WHEN Participated = 0 THEN 0
                             WHEN @N = 1 THEN @P_max
                             ELSE ROUND(@P_min + (@P_max - @P_min) * CAST((@N - Place) AS FLOAT) / CAST((@N - 1) AS FLOAT), 0) END AS F
                    FROM #CR_TeamScores;

                    SELECT DISTINCT a.EventUserID
                    INTO #CR_UserParticipants
                    FROM [OP].[tblAnswer] a
                    JOIN [OP].[tblEventQuestion] eqU ON a.EventQuestionID = eqU.id AND eqU.RoundID = @CR_RoundID AND eqU.ActiveFlg = 1
                    WHERE a.ActiveFlg = 1;

                    DECLARE @M INT = (SELECT COUNT(*) FROM #CR_UserParticipants);
                    IF @M = 0 SET @M = 1;
                    DECLARE @SP_min FLOAT = CASE WHEN @M <= 5 THEN 50.0 WHEN @M <= 10 THEN 40.0 WHEN @M <= 20 THEN 30.0 ELSE 20.0 END;

                    SELECT eu.id AS EventUserID,
                           ISNULL(SUM(ss.S), 0) AS RawSSum,
                           CAST(CASE WHEN up.EventUserID IS NULL THEN 0 ELSE 1 END AS BIT) AS Participated
                    INTO #CR_ShadowBase
                    FROM [EJ].[tblEventUser] eu
                    LEFT JOIN #CR_UserParticipants up ON up.EventUserID = eu.id
                    LEFT JOIN [OP].[tblShadowScore] ss ON eu.id = ss.EventUserID AND ss.EventQuestionID IN (SELECT id FROM [OP].[tblEventQuestion] WHERE RoundID = @CR_RoundID AND ActiveFlg = 1)
                    WHERE eu.EventID = @EventID AND eu.ActiveFlg = 1
                    GROUP BY eu.id, up.EventUserID;

                    SELECT EventUserID, RawSSum, Participated,
                           CASE WHEN Participated = 1
                                THEN RANK() OVER (PARTITION BY Participated ORDER BY RawSSum DESC)
                                ELSE @M + 1 END AS Place
                    INTO #CR_ShadowScores
                    FROM #CR_ShadowBase;

                    DELETE FROM [OP].[tblShadowRoundScore] WHERE RoundID = @CR_RoundID;
                    INSERT INTO [OP].[tblShadowRoundScore] (RoundID, EventUserID, RawSSum, Place, F)
                    SELECT @CR_RoundID, EventUserID, RawSSum, Place,
                        CASE WHEN Participated = 0 THEN 0
                             WHEN @M = 1 THEN @P_max
                             ELSE ROUND(@SP_min + (@P_max - @SP_min) * CAST((@M - Place) AS FLOAT) / CAST((@M - 1) AS FLOAT), 0) END AS F
                    FROM #CR_ShadowScores;
                END
                ELSE IF @CR_FPointMode = 'fixed'
                BEGIN
                    INSERT INTO [OP].[tblRoundScore] (RoundID, TeamID, RawSSum, Place, F)
                    SELECT @CR_RoundID, rs.TeamID, rs.RawSSum, rs.Place, CASE WHEN rs.Participated = 1 THEN ISNULL(fp.Points, 0) ELSE 0 END
                    FROM #CR_TeamScores rs
                    LEFT JOIN [OP].[tblRoundTypeFixedPoints] fp ON fp.RoundTypeID = @CR_RoundTypeID AND fp.RankPlace = rs.Place;
                END
            END
            ELSE
            BEGIN
                -- manual_display (pl. Mozaik, Karaoke) és after_question (pl. duel_speed) körök lezárásakor
                -- biztosítjuk, hogy minden aktív csapat szerepeljen a tblRoundScore-ban, és a Place helyes legyen.
                SELECT
                    t.id AS TeamID,
                    ISNULL(rsExisting.RawSSum, ISNULL(qsAgg.RawSSum, ISNULL(rsExisting.F, 0))) AS RawSSum,
                    ISNULL(rsExisting.F, 0) AS F
                INTO #CR_ManualBase
                FROM [OP].[tblTeam] t
                LEFT JOIN [OP].[tblRoundScore] rsExisting ON rsExisting.RoundID = @CR_RoundID AND rsExisting.TeamID = t.id
                OUTER APPLY (
                    SELECT SUM(qs.RawS) AS RawSSum
                    FROM [OP].[tblQuestionScore] qs
                    JOIN [OP].[tblEventQuestion] eqM ON qs.EventQuestionID = eqM.id
                    WHERE eqM.RoundID = @CR_RoundID AND eqM.ActiveFlg = 1 AND qs.TeamID = t.id
                ) qsAgg
                WHERE t.EventID = @EventID AND t.ActiveFlg = 1;

                DELETE FROM [OP].[tblRoundScore] WHERE RoundID = @CR_RoundID;

                INSERT INTO [OP].[tblRoundScore] (RoundID, TeamID, RawSSum, Place, F)
                SELECT
                    @CR_RoundID,
                    mb.TeamID,
                    mb.RawSSum,
                    RANK() OVER (ORDER BY mb.F DESC, mb.RawSSum DESC) AS Place,
                    mb.F
                FROM #CR_ManualBase mb;
            END

            -- Merge unsynced EVENT/NOW stats (SyncFlg = 0) into ALL-TIME OP.tblQuestion (normal main_quiz, non-no_options only)
            ;WITH RoundUnsynced AS (
                SELECT
                    eq.id AS EventQuestionID,
                    eq.QuestionID,
                    ISNULL(eq.SubmittedTotal, 0) AS SubmittedTotal,
                    ISNULL(eq.CorrectTotal, 0) AS CorrectTotal,
                    ISNULL(eq.ReactHeart, 0) AS ReactHeart,
                    ISNULL(eq.ReactLaugh, 0) AS ReactLaugh,
                    ISNULL(eq.ReactFire, 0) AS ReactFire,
                    ISNULL(eq.ReactSad, 0) AS ReactSad,
                    ISNULL(eq.ReactPoop, 0) AS ReactPoop,
                    eq.FastestElapsedSec,
                    eq.FastestNickname,
                    eq.FastestTeamName
                FROM [OP].[tblEventQuestion] eq
                JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
                JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
                JOIN [OP].[tblRound] r ON eq.RoundID = r.id
                JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                WHERE eq.RoundID = @CR_RoundID
                  AND eq.EventID = @EventID
                  AND eq.ActiveFlg = 1
                  AND ISNULL(eq.SyncFlg, 0) = 0
                  AND LOWER(LTRIM(RTRIM(qt.Code))) != N'no_options'
                  AND LOWER(LTRIM(RTRIM(rt.Code))) = N'main_quiz'
            ),
            PerQuestionAgg AS (
                SELECT
                    ru.QuestionID,
                    SUM(ru.SubmittedTotal) AS SubmittedTotal,
                    SUM(ru.CorrectTotal) AS CorrectTotal,
                    SUM(ru.ReactHeart) AS ReactHeart,
                    SUM(ru.ReactLaugh) AS ReactLaugh,
                    SUM(ru.ReactFire) AS ReactFire,
                    SUM(ru.ReactSad) AS ReactSad,
                    SUM(ru.ReactPoop) AS ReactPoop
                FROM RoundUnsynced ru
                GROUP BY ru.QuestionID
            ),
            PerQuestionFastest AS (
                SELECT
                    ru.QuestionID,
                    ru.FastestElapsedSec,
                    ru.FastestNickname,
                    ru.FastestTeamName,
                    ROW_NUMBER() OVER (
                        PARTITION BY ru.QuestionID
                        ORDER BY ru.FastestElapsedSec ASC, ru.EventQuestionID ASC
                    ) AS rn
                FROM RoundUnsynced ru
                WHERE ru.FastestElapsedSec IS NOT NULL
            )
            UPDATE q
            SET
                q.SubmittedTotal = ISNULL(q.SubmittedTotal, 0) + agg.SubmittedTotal,
                q.CorrectTotal   = ISNULL(q.CorrectTotal,   0) + agg.CorrectTotal,
                q.ReactHeart     = ISNULL(q.ReactHeart,     0) + agg.ReactHeart,
                q.ReactLaugh     = ISNULL(q.ReactLaugh,     0) + agg.ReactLaugh,
                q.ReactFire      = ISNULL(q.ReactFire,      0) + agg.ReactFire,
                q.ReactSad       = ISNULL(q.ReactSad,       0) + agg.ReactSad,
                q.ReactPoop      = ISNULL(q.ReactPoop,      0) + agg.ReactPoop,
                q.FastestElapsedSec = CASE
                    WHEN f.FastestElapsedSec IS NOT NULL
                     AND (q.FastestElapsedSec IS NULL OR f.FastestElapsedSec < q.FastestElapsedSec)
                    THEN f.FastestElapsedSec
                    ELSE q.FastestElapsedSec
                END,
                q.FastestNickname = CASE
                    WHEN f.FastestElapsedSec IS NOT NULL
                     AND (q.FastestElapsedSec IS NULL OR f.FastestElapsedSec < q.FastestElapsedSec)
                    THEN f.FastestNickname
                    ELSE q.FastestNickname
                END,
                q.FastestTeamName = CASE
                    WHEN f.FastestElapsedSec IS NOT NULL
                     AND (q.FastestElapsedSec IS NULL OR f.FastestElapsedSec < q.FastestElapsedSec)
                    THEN f.FastestTeamName
                    ELSE q.FastestTeamName
                END
            FROM [OP].[tblQuestion] q
            JOIN PerQuestionAgg agg ON agg.QuestionID = q.id
            LEFT JOIN PerQuestionFastest f ON f.QuestionID = q.id AND f.rn = 1;

            UPDATE eq
            SET eq.SyncFlg = 1
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
            JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            WHERE eq.RoundID = @CR_RoundID
              AND eq.EventID = @EventID
              AND eq.ActiveFlg = 1
              AND ISNULL(eq.SyncFlg, 0) = 0
              AND LOWER(LTRIM(RTRIM(qt.Code))) != N'no_options'
              AND LOWER(LTRIM(RTRIM(rt.Code))) = N'main_quiz';

            DECLARE @ClosedStatusID INT = (SELECT id FROM [OP].[tblRoundStatus] WHERE Code = 'closed');
            UPDATE [OP].[tblRound] SET RoundStatusID = @ClosedStatusID WHERE id = @CR_RoundID AND EventID = @EventID;

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @CR_RoundID AS RoundID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @CR_RoundID AS RoundID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.PublishRound'
        BEGIN
            DECLARE @PR_RoundID INT = COALESCE(JSON_VALUE(@Json, '$.Payload.RoundID'), JSON_VALUE(@Json, '$.Payload.RoundId'));
            DECLARE @PubStatusID INT = (SELECT id FROM [OP].[tblRoundStatus] WHERE Code = 'published');
            UPDATE [OP].[tblRound] SET RoundStatusID = @PubStatusID WHERE id = @PR_RoundID AND EventID = @EventID;

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @PR_RoundID AS RoundID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @PR_RoundID AS RoundID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.SubmitAnswer'
        BEGIN
            DECLARE @SUB_EventQuestionID INT = COALESCE(
                CAST(JSON_VALUE(@Json, '$.Payload.EventQuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.ExtraQuestionId') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.QuestionID') AS INT),
                CAST(JSON_VALUE(@Json, '$.Payload.QuestionId') AS INT)
            );

            DECLARE @SubQID INT = NULL, @SubTypeCode NVARCHAR(16) = NULL, @SubRoundTypeCode NVARCHAR(50) = NULL,
                    @SubStatusCode NVARCHAR(16) = NULL, @SubActiveFlg BIT = 0, @SubClockPaused BIT = 0,
                    @SubTimeSec INT = 0, @SubAnswerStartedAtUtc DATETIME2 = NULL;

            SELECT
                @SubQID = eq.QuestionID,
                @SubTypeCode = LOWER(LTRIM(RTRIM(qt.Code))),
                @SubRoundTypeCode = LOWER(LTRIM(RTRIM(rt.Code))),
                @SubStatusCode = eq.StatusCode,
                @SubActiveFlg = eq.ActiveFlg,
                @SubClockPaused = ISNULL(eq.ClockPaused, 0),
                @SubTimeSec = ISNULL(eq.TimeSec, 0),
                @SubAnswerStartedAtUtc = eq.AnswerStartedAtUtc
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
            JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            WHERE eq.id = @SUB_EventQuestionID AND eq.EventID = @EventID;

            IF @SubQID IS NULL OR @SubActiveFlg != 1 OR @SubStatusCode != 'active'
            BEGIN
                THROW 50032, N'A kérdés már le van zárva vagy nem is aktív!', 1;
            END

            IF @SubTypeCode = 'no_options'
            BEGIN
                COMMIT TRANSACTION;
                SELECT 1 AS ReturnValue, N'Opció nélküli kérdéshez nem tartozik válaszbeküldés.' AS ReturnDescription;
                SELECT TargetGroup, EventName, CustomPayload AS PayloadJson FROM @SignalRTargets;
                RETURN;
            END

            IF @SubClockPaused = 1 OR @SubAnswerStartedAtUtc IS NULL
            BEGIN
                THROW 50032, N'A kérdés szünetel vagy még felolvasás alatt van!', 1;
            END

            -- Szerveroldali ElapsedMs (a kliens JSON ElapsedMs mezőjét soha nem olvassuk)
            DECLARE @MaxElapsedMs INT = CASE WHEN @SubTimeSec > 0 THEN @SubTimeSec * 1000 ELSE 0 END;
            DECLARE @SUB_ElapsedMs INT;

            IF @ServerElapsedMs IS NOT NULL
            BEGIN
                SET @SUB_ElapsedMs = CASE
                    WHEN @ServerElapsedMs < 0 THEN 0
                    WHEN @ServerElapsedMs > @MaxElapsedMs THEN @MaxElapsedMs
                    ELSE @ServerElapsedMs
                END;
            END
            ELSE
            BEGIN
                DECLARE @RawElapsedMs BIGINT = DATEDIFF_BIG(MILLISECOND, @SubAnswerStartedAtUtc, @NowUtc);
                IF @RawElapsedMs > (@MaxElapsedMs + 1000)
                BEGIN
                    THROW 50032, N'A kérdés már le van zárva vagy nem is aktív!', 1;
                END
                SET @SUB_ElapsedMs = CASE
                    WHEN @RawElapsedMs < 0 THEN 0
                    WHEN @RawElapsedMs > @MaxElapsedMs THEN @MaxElapsedMs
                    ELSE CAST(@RawElapsedMs AS INT)
                END;
            END

            IF @CallerEventUserID IS NULL THROW 50033, N'Nem vagy bejelentkezve az eseményre!', 1;

            UPDATE [OP].[tblTeamMember]
            SET LastSeenUtc = @NowUtc
            WHERE EventUserID = @CallerEventUserID AND ActiveFlg = 1
              AND (LastSeenUtc IS NULL OR LastSeenUtc < DATEADD(SECOND, -60, @NowUtc));

            DECLARE @HadPriorActiveAnswer BIT = CASE
                WHEN EXISTS (
                    SELECT 1
                    FROM [OP].[tblAnswer]
                    WHERE EventUserID = @CallerEventUserID
                      AND EventQuestionID = @SUB_EventQuestionID
                      AND ActiveFlg = 1
                ) THEN 1 ELSE 0
            END;

            UPDATE [OP].[tblAnswer] SET ActiveFlg = 0 WHERE EventUserID = @CallerEventUserID AND EventQuestionID = @SUB_EventQuestionID;

            DECLARE @AnsId INT;
            INSERT INTO [OP].[tblAnswer] (EventQuestionID, EventUserID, ReceivedAtUtc, ElapsedMs, ActiveFlg)
            VALUES (@SUB_EventQuestionID, @CallerEventUserID, @Now, @SUB_ElapsedMs, 1);
            SET @AnsId = SCOPE_IDENTITY();

            DECLARE @ItemsJson NVARCHAR(MAX) = JSON_QUERY(@Json, '$.Payload.Items');
            IF @ItemsJson IS NOT NULL
            BEGIN
                INSERT INTO [OP].[tblAnswerItem] (AnswerID, OptionID, MatchOptionID, SortIndex, TextValue)
                SELECT @AnsId,
                    JSON_VALUE(value, '$.OptionID'),
                    JSON_VALUE(value, '$.MatchOptionID'),
                    JSON_VALUE(value, '$.SortIndex'),
                    JSON_VALUE(value, '$.TextValue')
                FROM OPENJSON(@ItemsJson);
            END

            -- Szerveroldali CorrectFlg és Ratio (a kliens JSON Correct/Ratio mezőit soha nem olvassuk)
            DECLARE @CorrectFlg BIT = 0;
            DECLARE @Ratio DECIMAL(5,4) = 0.0000;

            IF @ServerRatio IS NOT NULL
            BEGIN
                SET @Ratio = CASE
                    WHEN @ServerRatio < 0.0000 THEN 0.0000
                    WHEN @ServerRatio > 1.0000 THEN 1.0000
                    ELSE @ServerRatio
                END;
                SET @CorrectFlg = CASE
                    WHEN @ServerCorrectFlg IS NOT NULL THEN CASE WHEN @Ratio >= 1.0000 THEN @ServerCorrectFlg ELSE 0 END
                    ELSE CASE WHEN @Ratio >= 1.0000 THEN 1 ELSE 0 END
                END;
            END
            ELSE IF @SubTypeCode IN ('single', 'multi', 'order', 'match', 'category')
            BEGIN
                SET @Ratio = ISNULL([OP].[fnCalculateAnswerRatio](@AnsId), 0.0000);
                IF @Ratio < 0.0000 SET @Ratio = 0.0000;
                IF @Ratio > 1.0000 SET @Ratio = 1.0000;
                SET @CorrectFlg = CASE WHEN @Ratio >= 1.0000 THEN 1 ELSE 0 END;
            END
            ELSE
            BEGIN
                -- freetext: kizárólag a C# kiértékelő által számolt @ServerRatio / @ServerCorrectFlg dönt
                SET @Ratio = 0.0000;
                SET @CorrectFlg = 0;
            END

            UPDATE [OP].[tblAnswer] SET CorrectFlg = @CorrectFlg, Ratio = @Ratio WHERE id = @AnsId;

            -- Increment/update EVENT/NOW stats on OP.tblEventQuestion (normal main_quiz, non-no_options only)
            IF @SubTypeCode != N'no_options' AND ISNULL(@SubRoundTypeCode, N'') = N'main_quiz'
            BEGIN
                IF @HadPriorActiveAnswer = 0
                BEGIN
                    DECLARE @SubIsCorrect BIT = CASE WHEN @CorrectFlg = 1 AND @Ratio >= 1.0 THEN 1 ELSE 0 END;
                    DECLARE @SubElapsedSec DECIMAL(8,3) = CASE WHEN @SubIsCorrect = 1 AND @SUB_ElapsedMs >= 0 THEN CAST(@SUB_ElapsedMs AS DECIMAL(8,3)) / 1000.0 ELSE NULL END;
                    DECLARE @SubNickname NVARCHAR(200) = NULL;
                    DECLARE @SubTeamName NVARCHAR(200) = NULL;

                    IF @SubElapsedSec IS NOT NULL
                    BEGIN
                        SELECT TOP 1
                            @SubNickname = COALESCE(
                                NULLIF(LTRIM(RTRIM(u.Nickname)), N''),
                                NULLIF(LTRIM(RTRIM(CONCAT(ISNULL(u.FirstName, N''), N' ', ISNULL(u.LastName, N'')))), N'')
                            )
                        FROM [EJ].[tblEventUser] eu
                        JOIN [EJ].[tblUser] u ON u.id = eu.UserID
                        WHERE eu.id = @CallerEventUserID;

                        SELECT TOP 1 @SubTeamName = k.Name
                        FROM [OP].[tblTeamMember] tm
                        JOIN [OP].[tblTeam] t ON t.id = tm.TeamID AND t.EventID = @EventID AND t.ActiveFlg = 1
                        JOIN [OP].[tblKabala] k ON k.id = t.KabalaID
                        WHERE tm.EventUserID = @CallerEventUserID AND tm.ActiveFlg = 1
                        ORDER BY tm.id DESC;
                    END

                    UPDATE [OP].[tblEventQuestion] WITH (UPDLOCK, ROWLOCK)
                    SET
                        SubmittedTotal = ISNULL(SubmittedTotal, 0) + 1,
                        CorrectTotal   = ISNULL(CorrectTotal, 0) + CASE WHEN @SubIsCorrect = 1 THEN 1 ELSE 0 END,
                        FastestElapsedSec = CASE
                            WHEN @SubElapsedSec IS NOT NULL
                             AND (FastestElapsedSec IS NULL OR @SubElapsedSec < FastestElapsedSec)
                            THEN @SubElapsedSec
                            ELSE FastestElapsedSec
                        END,
                        FastestNickname = CASE
                            WHEN @SubElapsedSec IS NOT NULL
                             AND (FastestElapsedSec IS NULL OR @SubElapsedSec < FastestElapsedSec)
                            THEN @SubNickname
                            ELSE FastestNickname
                        END,
                        FastestTeamName = CASE
                            WHEN @SubElapsedSec IS NOT NULL
                             AND (FastestElapsedSec IS NULL OR @SubElapsedSec < FastestElapsedSec)
                            THEN @SubTeamName
                            ELSE FastestTeamName
                        END
                    WHERE id = @SUB_EventQuestionID AND EventID = @EventID;
                END
                ELSE
                BEGIN
                    -- Player resubmitted: recompute active latest-answer counts & fastest for exactness
                    DECLARE @Recomp_Submitted INT = 0,
                            @Recomp_Correct INT = 0,
                            @Recomp_FastestSec DECIMAL(8,3) = NULL,
                            @Recomp_FastestNick NVARCHAR(200) = NULL,
                            @Recomp_FastestTeam NVARCHAR(200) = NULL;

                    SELECT
                        @Recomp_Submitted = COUNT(DISTINCT a.EventUserID),
                        @Recomp_Correct   = COUNT(DISTINCT CASE WHEN ISNULL(a.CorrectFlg, 0) = 1 AND ISNULL(a.Ratio, 0.0) >= 1.0 THEN a.EventUserID END)
                    FROM [OP].[tblAnswer] a
                    WHERE a.EventQuestionID = @SUB_EventQuestionID
                      AND a.ActiveFlg = 1;

                    SELECT TOP 1
                        @Recomp_FastestSec  = CAST(a.ElapsedMs AS DECIMAL(8,3)) / 1000.0,
                        @Recomp_FastestNick = COALESCE(
                            NULLIF(LTRIM(RTRIM(u.Nickname)), N''),
                            NULLIF(LTRIM(RTRIM(CONCAT(ISNULL(u.FirstName, N''), N' ', ISNULL(u.LastName, N'')))), N'')
                        ),
                        @Recomp_FastestTeam = k.Name
                    FROM [OP].[tblAnswer] a
                    LEFT JOIN [EJ].[tblEventUser] eu ON eu.id = a.EventUserID
                    LEFT JOIN [EJ].[tblUser] u ON u.id = eu.UserID
                    LEFT JOIN [OP].[tblTeamMember] tm ON tm.EventUserID = a.EventUserID AND tm.ActiveFlg = 1
                    LEFT JOIN [OP].[tblTeam] t ON t.id = tm.TeamID AND t.EventID = @EventID AND t.ActiveFlg = 1
                    LEFT JOIN [OP].[tblKabala] k ON k.id = t.KabalaID
                    WHERE a.EventQuestionID = @SUB_EventQuestionID
                      AND a.ActiveFlg = 1
                      AND ISNULL(a.CorrectFlg, 0) = 1
                      AND ISNULL(a.Ratio, 0.0) >= 1.0
                      AND a.ElapsedMs >= 0
                    ORDER BY a.ElapsedMs ASC, a.ReceivedAtUtc ASC, a.id ASC;

                    UPDATE [OP].[tblEventQuestion] WITH (UPDLOCK, ROWLOCK)
                    SET
                        SubmittedTotal    = ISNULL(@Recomp_Submitted, 0),
                        CorrectTotal      = ISNULL(@Recomp_Correct, 0),
                        FastestElapsedSec = @Recomp_FastestSec,
                        FastestNickname   = @Recomp_FastestNick,
                        FastestTeamName   = @Recomp_FastestTeam
                    WHERE id = @SUB_EventQuestionID AND EventID = @EventID;
                END
            END

            DECLARE @AnswerCount INT = (SELECT COUNT(DISTINCT EventUserID) FROM [OP].[tblAnswer] WHERE EventQuestionID = @SUB_EventQuestionID AND ActiveFlg = 1);
            DECLARE @RosterCount INT = (SELECT COUNT(DISTINCT tm.EventUserID) FROM [OP].[tblTeamMember] tm JOIN [OP].[tblTeam] t ON tm.TeamID = t.id WHERE t.EventID = @EventID AND t.ActiveFlg = 1 AND tm.ActiveFlg = 1);

            -- §5.4: EventQuestionID, AnswerCount, StateVersion mind a 4 csoportba (választott opció nélkül)
            DECLARE @SAPing NVARCHAR(MAX) = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @SUB_EventQuestionID AS EventQuestionID,
                    @CurrentStateVersion AS StateVersion,
                    @AnswerCount AS AnswerCount,
                    @RosterCount AS RosterCount,
                    JSON_QUERY((SELECT @SUB_EventQuestionID AS EventQuestionID, @CurrentStateVersion AS StateVersion, @AnswerCount AS AnswerCount, @RosterCount AS RosterCount FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', @Action, @SAPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', @Action, @SAPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_display', @Action, @SAPing);

            COMMIT TRANSACTION;
            SELECT 1 AS ReturnValue, N'Sikeres válaszadás' AS ReturnDescription;
            SELECT TargetGroup, EventName, CustomPayload AS PayloadJson FROM @SignalRTargets;
            RETURN;
        END
        ELSE IF @Action = N'Op.AdjustTeam'
        BEGIN
            DECLARE @ADJ_TeamID INT = JSON_VALUE(@Json, '$.Payload.TeamID');
            DECLARE @PenaltyTypeCode VARCHAR(50) = JSON_VALUE(@Json, '$.Payload.PenaltyTypeCode');
            DECLARE @ADJ_Direction NVARCHAR(50) = JSON_VALUE(@Json, '$.Payload.Direction');
            DECLARE @RawPointsStr NVARCHAR(100) = COALESCE(JSON_VALUE(@Json, '$.Payload.Points'), JSON_VALUE(@Json, '$.Payload.points'));
            DECLARE @ADJ_Points INT = NULL;

            IF @PenaltyTypeCode IN ('manual_plus', 'manual_minus')
            BEGIN
                DECLARE @BaseManualPoints INT = 1;
                IF @RawPointsStr IS NOT NULL
                BEGIN
                    SET @BaseManualPoints = TRY_CAST(@RawPointsStr AS INT);
                    IF @BaseManualPoints IS NULL
                       OR CAST(@BaseManualPoints AS NVARCHAR(100)) != LTRIM(RTRIM(@RawPointsStr))
                       OR @BaseManualPoints NOT IN (1, 2, 5, 10, 20)
                    BEGIN
                        THROW 50035, N'Érvénytelen pontérték! Az engedélyezett értékek: 1, 2, 5, 10, 20.', 1;
                    END
                END

                SET @ADJ_Points = CASE WHEN @PenaltyTypeCode = 'manual_minus' THEN -@BaseManualPoints ELSE @BaseManualPoints END;
            END
            ELSE
            BEGIN
                IF @RawPointsStr IS NOT NULL
                BEGIN
                    SET @ADJ_Points = TRY_CAST(@RawPointsStr AS INT);
                    IF @ADJ_Points IS NULL
                       OR CAST(@ADJ_Points AS NVARCHAR(100)) != LTRIM(RTRIM(@RawPointsStr))
                       OR @ADJ_Points NOT IN (1, 2, 5, 10, 20)
                    BEGIN
                        THROW 50035, N'Érvénytelen pontérték! Az engedélyezett értékek: 1, 2, 5, 10, 20.', 1;
                    END
                END
                IF @ADJ_Points IS NULL AND @ADJ_Direction IS NOT NULL
                BEGIN
                    SET @ADJ_Points = CASE WHEN @ADJ_Direction = 'plus' THEN 10 WHEN @ADJ_Direction = 'minus' THEN -10 ELSE 0 END;
                END
                IF @ADJ_Points IS NULL
                BEGIN
                    SET @ADJ_Points = (SELECT DefaultPoints FROM [OP].[tblPenaltyType] WHERE Code = @PenaltyTypeCode);
                    IF @ADJ_Points IS NULL SET @ADJ_Points = 0;
                END
            END

            DECLARE @PenaltyTypeID INT = (SELECT id FROM [OP].[tblPenaltyType] WHERE Code = @PenaltyTypeCode);

            DECLARE @ADJ_ActiveManualRoundID INT = (
                SELECT TOP 1 r.id
                FROM [OP].[tblRound] r
                JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                JOIN [OP].[tblRoundStatus] rs ON r.RoundStatusID = rs.id
                WHERE r.EventID = @EventID AND r.ActiveFlg = 1 AND rs.Code = 'active'
                  AND (
                      rt.Code = 'manual_display'
                      OR EXISTS (
                          SELECT 1 FROM [OP].[tblEventQuestion] eqNo
                          JOIN [OP].[tblQuestion] qNo ON eqNo.QuestionID = qNo.id
                          JOIN [OP].[tblQuestionType] qtNo ON qNo.QuestionTypeID = qtNo.id
                          WHERE eqNo.RoundID = r.id AND eqNo.StatusCode = 'active' AND eqNo.ActiveFlg = 1 AND qtNo.Code = 'no_options'
                      )
                  )
                ORDER BY r.SortIndex ASC, r.id ASC
            );

            IF @PenaltyTypeCode IN ('manual_plus', 'manual_minus') AND @ADJ_ActiveManualRoundID IS NOT NULL
            BEGIN
                -- Ha egy manual_display játék (pl. Karaoke) épp aktív, a +Pont / -Pont gomb annak a játéknak a pontját írja
                SET @PenaltyTypeID = (SELECT id FROM [OP].[tblPenaltyType] WHERE Code = 'karaoke_pro');
            END

            DECLARE @ADJ_EventUser BIGINT = (SELECT TOP 1 id FROM [EJ].[tblEventUser] WHERE EventID = @EventID AND UserID = @UserID AND ActiveFlg = 1);
            INSERT INTO [OP].[tblPenalty] (EventID, TeamID, Points, PenaltyTypeID, EventUserID, LastCreatedUserID)
            VALUES (@EventID, @ADJ_TeamID, @ADJ_Points, @PenaltyTypeID, @ADJ_EventUser, @UserID);

            IF @PenaltyTypeCode IN ('mozaik_correct', 'karaoke_pro')
               OR (@PenaltyTypeCode IN ('manual_plus', 'manual_minus') AND @ADJ_ActiveManualRoundID IS NOT NULL)
            BEGIN
                DECLARE @ADJ_RoundID INT = COALESCE(
                    TRY_CAST(JSON_VALUE(@Json, '$.Payload.RoundID') AS INT),
                    TRY_CAST(JSON_VALUE(@Json, '$.Payload.RoundId') AS INT),
                    @ADJ_ActiveManualRoundID
                );
                DECLARE @ADJ_EQID INT = NULL;

                IF @ADJ_RoundID IS NULL
                BEGIN
                    SELECT TOP 1 @ADJ_RoundID = r.id, @ADJ_EQID = eq.id
                    FROM [OP].[tblRound] r
                    JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                    JOIN [OP].[tblRoundStatus] rs ON r.RoundStatusID = rs.id
                    LEFT JOIN [OP].[tblEventQuestion] eq ON eq.RoundID = r.id AND eq.StatusCode = 'active' AND eq.ActiveFlg = 1
                    WHERE r.EventID = @EventID AND r.ActiveFlg = 1 AND rt.Code = 'manual_display'
                    ORDER BY
                        CASE WHEN eq.id IS NOT NULL THEN 0 WHEN rs.Code = 'active' THEN 1 WHEN rs.Code = 'closed' THEN 2 ELSE 3 END,
                        r.SortIndex ASC, r.id ASC;
                END
                ELSE
                BEGIN
                    SELECT TOP 1 @ADJ_EQID = eq.id
                    FROM [OP].[tblEventQuestion] eq
                    WHERE eq.RoundID = @ADJ_RoundID AND eq.StatusCode = 'active' AND eq.ActiveFlg = 1
                    ORDER BY eq.SortIndex ASC, eq.id ASC;
                END

                IF @ADJ_EQID IS NOT NULL AND @ADJ_TeamID IS NOT NULL
                BEGIN
                    MERGE INTO [OP].[tblQuestionScore] AS target
                    USING (SELECT @ADJ_EQID AS EventQuestionID, @ADJ_TeamID AS TeamID, CAST(@ADJ_Points AS DECIMAL(10,4)) AS Points) AS source
                    ON target.EventQuestionID = source.EventQuestionID AND target.TeamID = source.TeamID
                    WHEN MATCHED THEN
                        UPDATE SET RawS = target.RawS + source.Points, C = target.C + 1
                    WHEN NOT MATCHED THEN
                        INSERT (EventQuestionID, TeamID, RawS, C, W, SpeedT)
                        VALUES (source.EventQuestionID, source.TeamID, source.Points, 1, 0, 0);
                END

                IF @ADJ_RoundID IS NOT NULL AND @ADJ_TeamID IS NOT NULL
                BEGIN
                    MERGE INTO [OP].[tblRoundScore] AS target
                    USING (SELECT @ADJ_RoundID AS RoundID, @ADJ_TeamID AS TeamID, CAST(@ADJ_Points AS DECIMAL(10,4)) AS RawDelta, @ADJ_Points AS FDelta) AS source
                    ON target.RoundID = source.RoundID AND target.TeamID = source.TeamID
                    WHEN MATCHED THEN
                        UPDATE SET RawSSum = target.RawSSum + source.RawDelta, F = target.F + source.FDelta
                    WHEN NOT MATCHED THEN
                        INSERT (RoundID, TeamID, RawSSum, Place, F)
                        VALUES (source.RoundID, source.TeamID, source.RawDelta, 1, source.FDelta);

                    ;WITH RankedRound AS (
                        SELECT Place, RANK() OVER (ORDER BY F DESC, RawSSum DESC) AS NewPlace
                        FROM [OP].[tblRoundScore]
                        WHERE RoundID = @ADJ_RoundID
                    )
                    UPDATE RankedRound
                    SET Place = NewPlace;
                END
            END

            IF @PenaltyTypeCode = 'mozaik_wrong'
            BEGIN
                UPDATE eq
                SET eq.MosaicTipEventUserID = NULL,
                    eq.MosaicTipTeamID = NULL,
                    eq.ClockPaused = 0,
                    eq.AnswerStartedAtUtc = CASE
                        WHEN eq.ClockLeftMs IS NOT NULL AND eq.TimeSec IS NOT NULL
                        THEN DATEADD(MILLISECOND, -((eq.TimeSec * 1000) - eq.ClockLeftMs), @NowUtc)
                        ELSE ISNULL(eq.AnswerStartedAtUtc, @NowUtc)
                    END
                FROM [OP].[tblEventQuestion] eq
                WHERE eq.EventID = @EventID AND eq.StatusCode = 'active' AND eq.ActiveFlg = 1;

                DECLARE @ADJ_OutTeamsJson NVARCHAR(MAX) = ISNULL((
                    SELECT '[' + STRING_AGG(CAST(TeamID AS NVARCHAR(20)), ',') + ']'
                    FROM (
                        SELECT DISTINCT p.TeamID
                        FROM [OP].[tblPenalty] p
                        JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
                        WHERE p.EventID = @EventID AND pt.Code = 'mozaik_wrong' AND p.ActiveFlg = 1 AND p.TeamID IS NOT NULL
                    ) t
                ), '[]');

                IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID AND ISJSON(PayloadJson) = 1)
                BEGIN
                    UPDATE [OP].[DisplayCast]
                    SET PayloadJson = JSON_MODIFY(
                            JSON_MODIFY(
                                JSON_MODIFY(
                                    JSON_MODIFY(
                                        JSON_MODIFY(
                                            JSON_MODIFY(
                                                JSON_MODIFY(PayloadJson, '$.MosaicTipName', N''),
                                                '$.MosaicTipTeam', N''
                                            ),
                                            '$.TipName', NULL
                                        ),
                                        '$.TipTeam', NULL
                                    ),
                                    '$.ClockPhase', N'play'
                                ),
                                '$.ClockHold', CAST(0 AS BIT)
                            ),
                            '$.MosaicOutTeamIds', JSON_QUERY(@ADJ_OutTeamsJson)
                        ),
                        StateVersion = @NextStateVersion,
                        UpdatedAtUtc = @Now
                    WHERE EventID = @EventID AND ISJSON(PayloadJson) = 1;
                END
            END

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @ADJ_TeamID AS TeamID,
                    @ADJ_Points AS Points,
                    @PenaltyTypeCode AS PenaltyTypeCode,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @ADJ_TeamID AS TeamID, @ADJ_Points AS Points, @PenaltyTypeCode AS PenaltyTypeCode, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.JoinTeam'
        BEGIN
            DECLARE @JT_TeamID INT = TRY_CAST(JSON_VALUE(@Json, '$.Payload.TeamID') AS INT);
            DECLARE @JT_EventUserID BIGINT = (SELECT TOP 1 id FROM [EJ].[tblEventUser] WHERE EventID = @EventID AND UserID = @UserID AND ActiveFlg = 1);

            IF EXISTS (SELECT 1 FROM [OP].[tblEventQuestion] eq JOIN [OP].[tblRound] r ON eq.RoundID = r.id WHERE r.EventID = @EventID AND eq.StatusCode = 'active' AND eq.ActiveFlg = 1)
            BEGIN
                THROW 50036, N'A kérdés alatt nem válthatsz csapatot.', 1;
            END

            UPDATE [OP].[tblTeamMember] SET ActiveFlg = 0 WHERE EventUserID = @JT_EventUserID AND ActiveFlg = 1;

            IF NOT EXISTS (SELECT 1 FROM [OP].[tblTeamMember] WHERE TeamID = @JT_TeamID AND EventUserID = @JT_EventUserID)
            BEGIN
                INSERT INTO [OP].[tblTeamMember] (TeamID, EventUserID, ActiveFlg, LastSeenUtc) VALUES (@JT_TeamID, @JT_EventUserID, 1, @NowUtc);
            END
            ELSE
            BEGIN
                UPDATE [OP].[tblTeamMember] SET ActiveFlg = 1, LastSeenUtc = @NowUtc WHERE TeamID = @JT_TeamID AND EventUserID = @JT_EventUserID;
            END

            DECLARE @JT_Nickname NVARCHAR(200) = (
                SELECT TOP 1 u.Nickname
                FROM [EJ].[tblUser] u
                WHERE u.id = @UserID
            );
            DECLARE @JT_MemberCount INT = ISNULL((
                SELECT COUNT(*)
                FROM [OP].[tblTeamMember]
                WHERE TeamID = @JT_TeamID AND ActiveFlg = 1
            ), 0);
            DECLARE @JT_Online BIT = ISNULL((
                SELECT TOP 1 CAST(CASE WHEN tm.LastSeenUtc IS NOT NULL AND tm.LastSeenUtc >= DATEADD(MINUTE, -3, @NowUtc) THEN 1 ELSE 0 END AS BIT)
                FROM [OP].[tblTeamMember] tm
                WHERE tm.TeamID = @JT_TeamID AND tm.EventUserID = @JT_EventUserID AND tm.ActiveFlg = 1
            ), CAST(0 AS BIT));

            DECLARE @JT_InnerPayload NVARCHAR(MAX) = (
                SELECT
                    @JT_TeamID AS TeamID,
                    @JT_EventUserID AS EventUserID,
                    @JT_Nickname AS Nickname,
                    @JT_MemberCount AS MemberCount,
                    @JT_Online AS Online,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @JT_TeamID AS TeamID,
                    @JT_EventUserID AS EventUserID,
                    @JT_Nickname AS Nickname,
                    @JT_MemberCount AS MemberCount,
                    @JT_Online AS Online,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@JT_InnerPayload) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @JT_ConnPing NVARCHAR(MAX) = (
                SELECT
                    N'Op.ConnectionsChanged' AS Action,
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @EventID AS EventID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', N'Op.ConnectionsChanged', @JT_ConnPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', N'Op.ConnectionsChanged', @JT_ConnPing);
        END
        ELSE IF @Action = N'Op.ResetRound'
        BEGIN
            DECLARE @ResetRoundID INT = COALESCE(JSON_VALUE(@Json, '$.Payload.RoundID'), JSON_VALUE(@Json, '$.Payload.RoundId'));

            EXEC [OP].[spResetRoundData]
                @EventID = @EventID,
                @RoundID = @ResetRoundID,
                @Now = @Now;

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @ResetRoundID AS RoundID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @ResetRoundID AS RoundID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.ResetEvent'
        BEGIN
            DECLARE @RE_Confirm NVARCHAR(50) = JSON_VALUE(@Json, '$.Payload.Confirm');
            IF @RE_Confirm IS NULL OR @RE_Confirm COLLATE Latin1_General_CS_AS != N'RESET'
            BEGIN
                THROW 50040, N'A teljes esemény visszaállításához a Payload.Confirm mezőnek pontosan "RESET" értékűnek kell lennie.', 1;
            END

            IF NOT EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @EventID)
            BEGIN
                THROW 50040, N'Az esemény nem található.', 1;
            END

            -- 1. Minden forduló + extra játék visszaállítása (közös OP.spResetRoundData logika; tblQuestion / seed backup érintetlen)
            DECLARE @RE_Rounds INT = 0;
            DECLARE @RE_Answers INT = 0;
            DECLARE @RE_Scores INT = 0;

            EXEC [OP].[spResetRoundData]
                @EventID = @EventID,
                @RoundID = NULL,
                @Now = @Now,
                @RoundsAffected = @RE_Rounds OUTPUT,
                @AnswersDeleted = @RE_Answers OUTPUT,
                @ScoresDeleted = @RE_Scores OUTPUT;

            -- 2. Esemény-szintű OP állapot alapra (beállítások megtartása: DeskCountHint, MaxTeamSize, PlannedDurationMin, ShadowAwardFlg, CurrentFlg)
            UPDATE [OP].[tblEventSettings]
            SET PlayerFace = N'idle',
                Screen = N'idle',
                ScreenJson = NULL,
                AnswerStartedAtUtc = NULL,
                UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            DELETE FROM [OP].[DisplayCast]
            WHERE EventID = @EventID;

            IF OBJECT_ID('[OP].[tblDisplayBoard]', 'U') IS NOT NULL
                DELETE FROM [OP].[tblDisplayBoard] WHERE EventID = @EventID;

            IF OBJECT_ID('[OP].[tblBonusProof]', 'U') IS NOT NULL
                DELETE FROM [OP].[tblBonusProof] WHERE EventID = @EventID;

            -- 3. Csapatok / játékosok: OP.tblTeam fix kabala-csapat sorok maradnak (TeamsDeleted = 0), minden játékos kikerül
            DECLARE @RE_TeamMembersCleared INT = 0;
            DECLARE @RE_TeamsDeleted INT = 0;

            SELECT @RE_TeamMembersCleared = COUNT(*)
            FROM [OP].[tblTeamMember] tm
            JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
            WHERE t.EventID = @EventID
              AND tm.ActiveFlg = 1;

            UPDATE tm
            SET tm.ActiveFlg = 0,
                tm.LastSeenUtc = NULL
            FROM [OP].[tblTeamMember] tm
            JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
            WHERE t.EventID = @EventID
              AND (tm.ActiveFlg = 1 OR tm.LastSeenUtc IS NOT NULL);

            -- 4. Kapcsolatok: esemény összes játékos (gamer) és kijelző (display) kapcsolat törlése / lekapcsolása
            DECLARE @RE_ConnectionsDropped INT = 0;

            UPDATE [PTA].[tblEventDisplayToken]
            SET TokenActiveFlg = 0
            WHERE EventID = @EventID
              AND Module = 'op'
              AND TokenActiveFlg = 1;

            IF OBJECT_ID('[OP].[tblDisplayToken]', 'U') IS NOT NULL
            BEGIN
                UPDATE [OP].[tblDisplayToken]
                SET ActiveFlg = 0
                WHERE EventID = @EventID
                  AND ActiveFlg = 1;
            END

            IF OBJECT_ID('[OP].[tblClientConnection]', 'U') IS NOT NULL
            BEGIN
                INSERT INTO @DisconnectConns (ConnectionId, RoleGroup)
                SELECT DISTINCT ConnectionId, RoleGroup
                FROM [OP].[tblClientConnection]
                WHERE EventID = @EventID
                  AND ActiveFlg = 1
                  AND RoleGroup IN ('gamer', 'display');

                SELECT @RE_ConnectionsDropped = COUNT(DISTINCT ConnectionId)
                FROM @DisconnectConns;

                DELETE FROM [OP].[tblClientConnection]
                WHERE EventID = @EventID
                  AND RoleGroup IN ('gamer', 'display');
            END

            -- 5. SignalR: Op.EventReset (mind a 4 OP csoport) + Op.ConnectionsChanged (gamemaster + organizer)
            DECLARE @RE_InnerPayload NVARCHAR(MAX) = (
                SELECT
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @RE_EventResetPing NVARCHAR(MAX) = (
                SELECT
                    N'Op.EventReset' AS Action,
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@RE_InnerPayload) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @RE_ConnPing NVARCHAR(MAX) = (
                SELECT
                    N'Op.ConnectionsChanged' AS Action,
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@RE_InnerPayload) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamer', N'Op.EventReset', @RE_EventResetPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', N'Op.EventReset', @RE_EventResetPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', N'Op.EventReset', @RE_EventResetPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_display', N'Op.EventReset', @RE_EventResetPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', N'Op.ConnectionsChanged', @RE_ConnPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', N'Op.ConnectionsChanged', @RE_ConnPing);

            -- 6. Válasz JSON
            SET @ReturnDesc = N'Az esemény alaphelyzetbe állítva.';
            SET @ResultJson = (
                SELECT
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    @RE_Rounds AS [Counts.Rounds],
                    @RE_Answers AS [Counts.Answers],
                    @RE_Scores AS [Counts.Scores],
                    @RE_TeamMembersCleared AS [Counts.TeamMembersCleared],
                    @RE_TeamsDeleted AS [Counts.TeamsDeleted],
                    @RE_ConnectionsDropped AS [Counts.ConnectionsDropped]
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.LeaveTeam'
        BEGIN
            IF EXISTS (SELECT 1 FROM [OP].[tblEventQuestion] eq JOIN [OP].[tblRound] r ON eq.RoundID = r.id WHERE r.EventID = @EventID AND eq.StatusCode = 'active' AND eq.ActiveFlg = 1)
            BEGIN
                THROW 50040, N'A kérdés alatt nem válthatsz csapatot.', 1;
            END

            DECLARE @LT_EventUserID BIGINT = (SELECT TOP 1 id FROM [EJ].[tblEventUser] WHERE EventID = @EventID AND UserID = @UserID AND ActiveFlg = 1);
            DECLARE @LT_TeamID INT = NULL;
            IF @LT_EventUserID IS NOT NULL
            BEGIN
                SELECT TOP 1 @LT_TeamID = tm.TeamID
                FROM [OP].[tblTeamMember] tm
                JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
                WHERE tm.EventUserID = @LT_EventUserID
                  AND tm.ActiveFlg = 1
                  AND t.EventID = @EventID
                  AND t.ActiveFlg = 1
                ORDER BY tm.LastSeenUtc DESC, tm.id DESC;

                UPDATE [OP].[tblTeamMember] SET ActiveFlg = 0 WHERE EventUserID = @LT_EventUserID AND ActiveFlg = 1;
            END

            DECLARE @LT_Nickname NVARCHAR(200) = (
                SELECT TOP 1 u.Nickname
                FROM [EJ].[tblUser] u
                WHERE u.id = @UserID
            );
            DECLARE @LT_MemberCount INT = CASE
                WHEN @LT_TeamID IS NOT NULL THEN ISNULL((
                    SELECT COUNT(*)
                    FROM [OP].[tblTeamMember]
                    WHERE TeamID = @LT_TeamID AND ActiveFlg = 1
                ), 0)
                ELSE 0
            END;
            DECLARE @LT_Online BIT = CAST(0 AS BIT);

            DECLARE @LT_InnerPayload NVARCHAR(MAX) = (
                SELECT
                    @LT_TeamID AS TeamID,
                    @LT_EventUserID AS EventUserID,
                    @LT_Nickname AS Nickname,
                    @LT_MemberCount AS MemberCount,
                    @LT_Online AS Online,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @LT_TeamID AS TeamID,
                    @LT_EventUserID AS EventUserID,
                    @LT_Nickname AS Nickname,
                    @LT_MemberCount AS MemberCount,
                    @LT_Online AS Online,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@LT_InnerPayload) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            DECLARE @LT_ConnPing NVARCHAR(MAX) = (
                SELECT
                    N'Op.ConnectionsChanged' AS Action,
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @EventID AS EventID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', N'Op.ConnectionsChanged', @LT_ConnPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', N'Op.ConnectionsChanged', @LT_ConnPing);
        END
        ELSE IF @Action = N'Op.ClearTeamMembers'
        BEGIN
            DECLARE @CTM_EventUserID BIGINT = COALESCE(
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.EventUserID') AS BIGINT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.eventUserId') AS BIGINT)
            );

            UPDATE tm
            SET tm.ActiveFlg = 0
            FROM [OP].[tblTeamMember] tm
            JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
            WHERE t.EventID = @EventID
              AND tm.ActiveFlg = 1
              AND (@CTM_EventUserID IS NULL OR tm.EventUserID = @CTM_EventUserID);

            DECLARE @CTM_InnerPayload NVARCHAR(MAX) = (
                SELECT
                    @EventID AS EventID,
                    @CTM_EventUserID AS EventUserID,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @CTM_EventUserID AS EventUserID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@CTM_InnerPayload) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @CTM_ConnPing NVARCHAR(MAX) = (
                SELECT
                    N'Op.ConnectionsChanged' AS Action,
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @EventID AS EventID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', N'Op.ConnectionsChanged', @CTM_ConnPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', N'Op.ConnectionsChanged', @CTM_ConnPing);
        END
        ELSE IF @Action = N'Op.DisconnectDisplays'
        BEGIN
            DECLARE @DD_DisplayID INT = COALESCE(
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.DisplayID') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.displayId') AS INT)
            );

            UPDATE [PTA].[tblEventDisplayToken]
            SET TokenActiveFlg = 0
            WHERE EventID = @EventID
              AND Module = 'op'
              AND (@DD_DisplayID IS NULL OR id = @DD_DisplayID);

            IF OBJECT_ID('[OP].[tblClientConnection]', 'U') IS NOT NULL
            BEGIN
                INSERT INTO @DisconnectConns (ConnectionId, RoleGroup)
                SELECT DISTINCT ConnectionId, N'display'
                FROM [OP].[tblClientConnection]
                WHERE EventID = @EventID
                  AND RoleGroup = 'display'
                  AND ActiveFlg = 1
                  AND (@DD_DisplayID IS NULL OR DisplayID = @DD_DisplayID);

                UPDATE [OP].[tblClientConnection]
                SET ActiveFlg = 0
                WHERE EventID = @EventID
                  AND RoleGroup = 'display'
                  AND ActiveFlg = 1
                  AND (@DD_DisplayID IS NULL OR DisplayID = @DD_DisplayID);
            END

            DECLARE @DD_InnerPayload NVARCHAR(MAX) = (
                SELECT
                    @EventID AS EventID,
                    @DD_DisplayID AS DisplayID,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @DD_Ping NVARCHAR(MAX) = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @DD_DisplayID AS DisplayID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@DD_InnerPayload) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            DECLARE @DD_ConnPing NVARCHAR(MAX) = (
                SELECT
                    N'Op.ConnectionsChanged' AS Action,
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @EventID AS EventID, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_display', @Action, @DD_Ping),
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', N'Op.ConnectionsChanged', @DD_ConnPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', N'Op.ConnectionsChanged', @DD_ConnPing);
        END
        ELSE IF @Action = N'Op.React'
        BEGIN
            DECLARE @Glyph NVARCHAR(16) = LEFT(NULLIF(LTRIM(RTRIM(COALESCE(
                JSON_VALUE(@Json, '$.Payload.Glyph'),
                JSON_VALUE(@Json, '$.Payload.glyph')
            ))), N''), 16);

            DECLARE @React_EventQuestionID INT = COALESCE(
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.EventQuestionId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.QuestionId'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.ExtraQuestionID'))), N'') AS INT),
                TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(@Json, '$.Payload.ExtraQuestionId'))), N'') AS INT)
            );

            IF @React_EventQuestionID IS NOT NULL
            BEGIN
                IF NOT EXISTS (
                    SELECT 1
                    FROM [OP].[tblEventQuestion] eqR
                    WHERE eqR.id = @React_EventQuestionID
                      AND eqR.EventID = @EventID
                      AND eqR.ActiveFlg = 1
                )
                BEGIN
                    SET @React_EventQuestionID = NULL;
                END
            END

            IF @React_EventQuestionID IS NULL
            BEGIN
                SELECT TOP 1 @React_EventQuestionID = rAct.FocusedEventQuestionID
                FROM [OP].[tblRound] rAct
                JOIN [OP].[tblRoundStatus] rsAct ON rAct.RoundStatusID = rsAct.id
                JOIN [OP].[tblEventQuestion] eqF ON eqF.id = rAct.FocusedEventQuestionID
                WHERE rAct.EventID = @EventID
                  AND rAct.ActiveFlg = 1
                  AND rsAct.Code = 'active'
                  AND eqF.EventID = @EventID
                  AND eqF.ActiveFlg = 1
                  AND eqF.StatusCode IN ('active', 'stopped')
                ORDER BY rAct.SortIndex ASC, rAct.id ASC;
            END

            IF @React_EventQuestionID IS NULL
            BEGIN
                SELECT TOP 1 @React_EventQuestionID = eqLast.id
                FROM [OP].[tblEventQuestion] eqLast
                WHERE eqLast.EventID = @EventID
                  AND eqLast.ActiveFlg = 1
                  AND eqLast.StatusCode IN ('active', 'stopped')
                ORDER BY
                    CASE WHEN eqLast.StatusCode = 'active' THEN 0 ELSE 1 END,
                    COALESCE(eqLast.StoppedAtUtc, eqLast.StartedAtUtc) DESC,
                    eqLast.id DESC;
            END

            IF @React_EventQuestionID IS NOT NULL
               AND @CallerEventUserID IS NOT NULL
               AND @Glyph IS NOT NULL
               AND OBJECT_ID('[OP].[tblQuestionReaction]', 'U') IS NOT NULL
            BEGIN
                MERGE INTO [OP].[tblQuestionReaction] WITH (HOLDLOCK) AS target
                USING (
                    SELECT
                        @React_EventQuestionID AS EventQuestionID,
                        @CallerEventUserID AS EventUserID,
                        @Glyph AS Glyph
                ) AS source
                ON target.EventQuestionID = source.EventQuestionID
                   AND target.EventUserID = source.EventUserID
                WHEN MATCHED THEN
                    UPDATE SET
                        Glyph = source.Glyph,
                        CreatedAtUtc = @Now,
                        ActiveFlg = 1
                WHEN NOT MATCHED THEN
                    INSERT (EventQuestionID, EventUserID, Glyph, CreatedAtUtc, ActiveFlg)
                    VALUES (source.EventQuestionID, source.EventUserID, source.Glyph, @Now, 1);
            END

            -- Every Op.React counts for EVENT/NOW stats (normal main_quiz, non-no_options only)
            IF @React_EventQuestionID IS NOT NULL AND @Glyph IS NOT NULL
            BEGIN
                DECLARE @React_IsTrackable BIT = 0;
                SELECT @React_IsTrackable = CASE
                    WHEN LOWER(LTRIM(RTRIM(qt.Code))) != N'no_options'
                     AND LOWER(LTRIM(RTRIM(rt.Code))) = N'main_quiz'
                    THEN 1 ELSE 0
                END
                FROM [OP].[tblEventQuestion] eq
                JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
                JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
                JOIN [OP].[tblRound] r ON eq.RoundID = r.id
                JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
                WHERE eq.id = @React_EventQuestionID
                  AND eq.EventID = @EventID
                  AND eq.ActiveFlg = 1;

                IF @React_IsTrackable = 1
                BEGIN
                    -- Use binary collation for surrogate-pair emoji comparisons (immune to non-SC DB collations)
                    DECLARE @ReactKey NVARCHAR(16) = CASE
                        WHEN LOWER(@Glyph) = N'heart'
                          OR @Glyph COLLATE Latin1_General_100_BIN2 IN (
                                 NCHAR(0x2764) + NCHAR(0xFE0F),
                                 NCHAR(0x2764),
                                 NCHAR(0x2665) + NCHAR(0xFE0F),
                                 NCHAR(0x2665)
                             )
                        THEN N'heart'
                        WHEN LOWER(@Glyph) = N'laugh'
                          OR @Glyph COLLATE Latin1_General_100_BIN2 IN (
                                 NCHAR(0xD83D) + NCHAR(0xDE02),
                                 NCHAR(0xD83E) + NCHAR(0xDD23)
                             )
                        THEN N'laugh'
                        WHEN LOWER(@Glyph) = N'fire'
                          OR @Glyph COLLATE Latin1_General_100_BIN2 = (NCHAR(0xD83D) + NCHAR(0xDD25))
                        THEN N'fire'
                        WHEN LOWER(@Glyph) = N'sad'
                          OR @Glyph COLLATE Latin1_General_100_BIN2 IN (
                                 NCHAR(0xD83D) + NCHAR(0xDE22),
                                 NCHAR(0xD83D) + NCHAR(0xDE2D)
                             )
                        THEN N'sad'
                        WHEN LOWER(@Glyph) = N'poop'
                          OR @Glyph COLLATE Latin1_General_100_BIN2 = (NCHAR(0xD83D) + NCHAR(0xDCA9))
                        THEN N'poop'
                        ELSE NULL
                    END;

                    IF @ReactKey IS NOT NULL
                    BEGIN
                        IF OBJECT_ID('[OP].[tblQuestionReactionLog]', 'U') IS NOT NULL
                        BEGIN
                            INSERT INTO [OP].[tblQuestionReactionLog] (EventQuestionID, EventUserID, Glyph, ReactionKey, CreatedAtUtc)
                            VALUES (@React_EventQuestionID, @CallerEventUserID, @Glyph, @ReactKey, @Now);
                        END

                        UPDATE [OP].[tblEventQuestion] WITH (UPDLOCK, ROWLOCK)
                        SET
                            ReactHeart = ISNULL(ReactHeart, 0) + CASE WHEN @ReactKey = N'heart' THEN 1 ELSE 0 END,
                            ReactLaugh = ISNULL(ReactLaugh, 0) + CASE WHEN @ReactKey = N'laugh' THEN 1 ELSE 0 END,
                            ReactFire  = ISNULL(ReactFire,  0) + CASE WHEN @ReactKey = N'fire'  THEN 1 ELSE 0 END,
                            ReactSad   = ISNULL(ReactSad,   0) + CASE WHEN @ReactKey = N'sad'   THEN 1 ELSE 0 END,
                            ReactPoop  = ISNULL(ReactPoop,  0) + CASE WHEN @ReactKey = N'poop'  THEN 1 ELSE 0 END
                        WHERE id = @React_EventQuestionID AND EventID = @EventID;
                    END
                END
            END

            DECLARE @ReactPing NVARCHAR(MAX) = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @React_EventQuestionID AS EventQuestionID,
                    @Glyph AS Glyph,
                    @CurrentStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @React_EventQuestionID AS EventQuestionID, @Glyph AS Glyph, @CurrentStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', @Action, @ReactPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', @Action, @ReactPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_display', @Action, @ReactPing);

            COMMIT TRANSACTION;
            SELECT 1 AS ReturnValue, N'Sikeres művelet' AS ReturnDescription;
            SELECT TargetGroup, EventName, CustomPayload AS PayloadJson FROM @SignalRTargets;
            RETURN;
        END
        ELSE IF @Action = N'Op.MosaicBuzz'
        BEGIN
            DECLARE @MB_EventUser BIGINT = (SELECT TOP 1 id FROM [EJ].[tblEventUser] WHERE EventID = @EventID AND UserID = @UserID AND ActiveFlg = 1);
            DECLARE @MB_TeamID INT = COALESCE(CAST(JSON_VALUE(@Json, '$.Payload.TeamID') AS INT), (SELECT TOP 1 TeamID FROM [OP].[tblTeamMember] WHERE EventUserID = @MB_EventUser AND ActiveFlg = 1));
            DECLARE @MB_TeamName NVARCHAR(100) = COALESCE(JSON_VALUE(@Json, '$.Payload.TeamName'), (SELECT k.Name FROM [OP].[tblTeam] t JOIN [OP].[tblKabala] k ON t.KabalaID = k.id WHERE t.id = @MB_TeamID));
            DECLARE @MB_Nickname NVARCHAR(100) = COALESCE(JSON_VALUE(@Json, '$.Payload.Nickname'), (SELECT Nickname FROM [EJ].[tblUser] WHERE id = @UserID));
            DECLARE @MB_LeftMs INT = COALESCE(
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.LeftMs') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.ClockLeftMs') AS INT)
            );

            DECLARE @MB_RoundTipEnabled BIT = NULL;
            DECLARE @MB_EQID INT = NULL;
            SELECT TOP 1
                @MB_EQID = eq.id,
                @MB_RoundTipEnabled = ISNULL(r.TipEnabled, 0)
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            WHERE r.EventID = @EventID
              AND eq.StatusCode = 'active'
              AND eq.ActiveFlg = 1
              AND r.ActiveFlg = 1
              AND rt.Code = 'manual_display'
            ORDER BY eq.StartedAtUtc DESC, eq.id DESC;

            IF @MB_EQID IS NOT NULL AND @MB_RoundTipEnabled = 0
            BEGIN
                THROW 50038, N'Ebben a fordulóban a tippelés nem engedélyezett!', 1;
            END
            IF @MB_EQID IS NULL AND EXISTS (
                SELECT 1
                FROM [OP].[tblRound] r
                JOIN [OP].[tblRoundStatus] rs ON r.RoundStatusID = rs.id
                WHERE r.EventID = @EventID AND r.ActiveFlg = 1 AND rs.Code = 'active' AND ISNULL(r.TipEnabled, 0) = 0
            )
            BEGIN
                THROW 50038, N'Ebben a fordulóban a tippelés nem engedélyezett!', 1;
            END

            DECLARE @MB_Accepted BIT = 0;

            IF @MB_EQID IS NOT NULL
               AND @MB_TeamID IS NOT NULL
               AND NOT EXISTS (
                   SELECT 1 FROM [OP].[tblPenalty] p
                   JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
                   WHERE p.EventID = @EventID AND p.TeamID = @MB_TeamID AND pt.Code = 'mozaik_wrong' AND p.ActiveFlg = 1
               )
            BEGIN
                UPDATE eq WITH (UPDLOCK, ROWLOCK)
                SET eq.MosaicTipEventUserID = @MB_EventUser,
                    eq.MosaicTipTeamID = @MB_TeamID,
                    eq.ClockPaused = 1,
                    eq.ClockLeftMs = COALESCE(@MB_LeftMs, eq.ClockLeftMs)
                FROM [OP].[tblEventQuestion] eq
                WHERE eq.id = @MB_EQID
                  AND eq.StatusCode = 'active'
                  AND eq.MosaicTipTeamID IS NULL
                  AND eq.MosaicTipEventUserID IS NULL;

                IF @@ROWCOUNT = 1
                BEGIN
                    SET @MB_Accepted = 1;
                END
            END

            IF @MB_Accepted = 0
            BEGIN
                COMMIT TRANSACTION;
                SELECT 1 AS ReturnValue, N'Tipp figyelmen kívül hagyva.' AS ReturnDescription;
                SELECT TargetGroup, EventName, CustomPayload AS PayloadJson FROM @SignalRTargets;
                RETURN;
            END

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID AND ISJSON(PayloadJson) = 1)
            BEGIN
                UPDATE [OP].[DisplayCast]
                SET PayloadJson = JSON_MODIFY(
                        JSON_MODIFY(
                            JSON_MODIFY(
                                JSON_MODIFY(
                                    JSON_MODIFY(
                                        JSON_MODIFY(PayloadJson, '$.MosaicTipName', ISNULL(@MB_Nickname, N'')),
                                        '$.MosaicTipTeam', ISNULL(@MB_TeamName, N'')
                                    ),
                                    '$.TipName', NULL
                                ),
                                '$.TipTeam', NULL
                            ),
                            '$.ClockPhase', N'paused'
                        ),
                        '$.ClockHold', CAST(1 AS BIT)
                    ),
                    StateVersion = @NextStateVersion,
                    UpdatedAtUtc = @Now
                WHERE EventID = @EventID AND ISJSON(PayloadJson) = 1;
            END

            DECLARE @MB_InnerPayload NVARCHAR(MAX) = (
                SELECT
                    @MB_TeamID AS TeamID,
                    @MB_TeamName AS TeamName,
                    @MB_TeamName AS TipTeam,
                    @MB_Nickname AS Nickname,
                    @MB_Nickname AS TipName,
                    @MB_EventUser AS EventUserID,
                    CAST(1 AS BIT) AS Hold,
                    CAST(1 AS BIT) AS ClockHold,
                    N'paused' AS ClockPhase,
                    @MB_LeftMs AS LeftMs,
                    @MB_LeftMs AS ClockLeftMs,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @MB_TeamID AS TeamID,
                    @MB_TeamName AS TeamName,
                    @MB_TeamName AS TipTeam,
                    @MB_Nickname AS Nickname,
                    @MB_Nickname AS TipName,
                    @MB_EventUser AS EventUserID,
                    CAST(1 AS BIT) AS Hold,
                    CAST(1 AS BIT) AS ClockHold,
                    N'paused' AS ClockPhase,
                    @MB_LeftMs AS LeftMs,
                    @MB_LeftMs AS ClockLeftMs,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@MB_InnerPayload) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action = N'Op.MosaicJudge'
        BEGIN
            DECLARE @MJ_TeamID INT = JSON_VALUE(@Json, '$.Payload.TeamID');
            DECLARE @MJ_CorrectFlg BIT = JSON_VALUE(@Json, '$.Payload.CorrectFlg');

            UPDATE [OP].[tblEventQuestion]
            SET MosaicTipEventUserID = NULL,
                MosaicTipTeamID = NULL,
                ClockPaused = 0
            WHERE EventID = @EventID AND StatusCode = 'active' AND ActiveFlg = 1;

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @MJ_TeamID AS TeamID,
                    @MJ_CorrectFlg AS CorrectFlg,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @MJ_TeamID AS TeamID, @MJ_CorrectFlg AS CorrectFlg, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action IN (N'Op.SetRoundTip', N'Op.UpdateRound')
        BEGIN
            DECLARE @UR_RoundID INT = COALESCE(
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.RoundID') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.RoundId') AS INT),
                TRY_CAST(JSON_VALUE(@Json, '$.Payload.roundId') AS INT)
            );
            DECLARE @UR_RawTip NVARCHAR(32) = COALESCE(
                JSON_VALUE(@Json, '$.Payload.TipEnabled'),
                JSON_VALUE(@Json, '$.Payload.tipEnabled'),
                JSON_VALUE(@Json, '$.Payload.Tipp'),
                JSON_VALUE(@Json, '$.Payload.tipp'),
                JSON_VALUE(@Json, '$.Payload.Tip'),
                JSON_VALUE(@Json, '$.Payload.tip')
            );
            DECLARE @UR_TipEnabled BIT = CASE
                WHEN LOWER(LTRIM(RTRIM(ISNULL(@UR_RawTip, N'')))) IN (N'1', N'true', N'igen', N'yes', N'x') THEN 1
                ELSE 0
            END;

            UPDATE [OP].[tblRound]
            SET TipEnabled = @UR_TipEnabled
            WHERE id = @UR_RoundID AND EventID = @EventID;

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @UR_RoundID AS RoundID,
                    @UR_TipEnabled AS TipEnabled,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @UR_RoundID AS RoundID, @UR_TipEnabled AS TipEnabled, @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE IF @Action IN (N'Op.KaraokeSet', N'Op.StartExtra', N'Op.StopExtra', N'Op.ResetExtra')
        BEGIN
            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY((SELECT @NextStateVersion AS StateVersion FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
            );
        END
        ELSE
        BEGIN
            DECLARE @Err NVARCHAR(200) = N'Ismeretlen Olimpub Action: ' + ISNULL(@Action, ''); THROW 50040, @Err, 1;
        END

        -- §5.2: Ha kérdéslapot indító parancs volt (@CardEQID IS NOT NULL), összerakjuk a teljes kérdéslapot helyes válasz nélkül
        IF @CardEQID IS NOT NULL
        BEGIN
            DECLARE @C_RoundID INT, @C_SortIndex INT, @C_TopicName NVARCHAR(200), @C_Prompt NVARCHAR(MAX), @C_TypeCode NVARCHAR(32), @C_TimeSec INT;
            DECLARE @C_ImageKey NVARCHAR(500), @C_ImageUrl NVARCHAR(500), @C_AudioKey NVARCHAR(500), @C_AudioUrl NVARCHAR(500), @C_MediaUrl NVARCHAR(500);
            DECLARE @C_QuestionID INT, @C_StartedAt DATETIMEOFFSET, @C_AnswerStartedAt DATETIMEOFFSET, @C_ClockPaused BIT, @C_ClockLeftMs INT;

            SELECT
                @C_QuestionID = eq.QuestionID,
                @C_RoundID = eq.RoundID,
                @C_SortIndex = eq.SortIndex,
                @C_TopicName = COALESCE(topR.Name, topQ.Name, rt.Name, N''),
                @C_Prompt = q.Prompt,
                @C_TypeCode = qt.Code,
                @C_TimeSec = eq.TimeSec,
                @C_StartedAt = TODATETIMEOFFSET(eq.StartedAtUtc, 0),
                @C_AnswerStartedAt = TODATETIMEOFFSET(eq.AnswerStartedAtUtc, 0),
                @C_ClockPaused = ISNULL(eq.ClockPaused, 1),
                @C_ClockLeftMs = ISNULL(eq.ClockLeftMs, eq.TimeSec * 1000),
                @C_ImageKey = q.ImageKey,
                @C_ImageUrl = CASE WHEN q.ImageKey IS NOT NULL AND q.ImageKey != ''
                                   THEN CASE WHEN q.ImageKey LIKE 'http%' THEN q.ImageKey ELSE @BlobBaseUrl + q.ImageKey END
                                   ELSE q.MediaUrl
                              END,
                @C_AudioKey = q.AudioKey,
                @C_AudioUrl = CASE WHEN q.AudioKey IS NOT NULL AND q.AudioKey != ''
                                   THEN CASE WHEN q.AudioKey LIKE 'http%' THEN q.AudioKey ELSE @BlobBaseUrl + q.AudioKey END
                                   ELSE NULL
                              END,
                @C_MediaUrl = q.MediaUrl
            FROM [OP].[tblEventQuestion] eq
            JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
            JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
            JOIN [OP].[tblRound] r ON eq.RoundID = r.id
            JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
            LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
            LEFT JOIN [OP].[tblTopic] topQ ON q.TopicID = topQ.id
            WHERE eq.id = @CardEQID;

            DECLARE @C_AnswersJson NVARCHAR(MAX) = CASE
                WHEN @C_TypeCode IN ('freetext', 'no_options') THEN '[]'
                ELSE ISNULL((SELECT '[' + STRING_AGG('"' + STRING_ESCAPE(ISNULL(qo.Value, N''), 'json') + '"', ',') WITHIN GROUP (ORDER BY qo.SortIndex ASC, qo.id ASC) + ']' FROM [OP].[tblQuestionOption] qo WHERE qo.QuestionID = @C_QuestionID AND qo.ListType IN ('options', 'left')), '[]')
            END;

            DECLARE @C_MatchesJson NVARCHAR(MAX) = ISNULL((
                SELECT '[' + STRING_AGG('"' + STRING_ESCAPE(ISNULL(qo.Value, N''), 'json') + '"', ',') WITHIN GROUP (ORDER BY qo.SortIndex ASC, qo.id ASC) + ']'
                FROM [OP].[tblQuestionOption] qo
                WHERE qo.QuestionID = @C_QuestionID AND qo.ListType = 'right'
            ), '[]');

            DECLARE @C_CategoriesJson NVARCHAR(MAX) = CASE
                WHEN @C_TypeCode = 'category' THEN ISNULL((
                    SELECT '[' + STRING_AGG('"' + STRING_ESCAPE(ISNULL(cat.Value, N''), 'json') + '"', ',') WITHIN GROUP (ORDER BY cat.MinSort ASC) + ']'
                    FROM (
                        SELECT qo.Value, MIN(qo.SortIndex) AS MinSort
                        FROM [OP].[tblQuestionOption] qo
                        WHERE qo.QuestionID = @C_QuestionID AND qo.ListType = 'right' AND qo.Value IS NOT NULL AND LTRIM(RTRIM(qo.Value)) != ''
                        GROUP BY qo.Value
                    ) cat
                ), '[]')
                ELSE '[]'
            END;

            DECLARE @C_OptionsJson NVARCHAR(MAX) = ISNULL((
                SELECT id, ListType, Value, SortIndex
                FROM [OP].[tblQuestionOption]
                WHERE QuestionID = @C_QuestionID
                ORDER BY SortIndex ASC, id ASC
                FOR JSON PATH
            ), '[]');

            DECLARE @CardInnerJson NVARCHAR(MAX) = (
                SELECT
                    'question' AS Screen,
                    'question' AS Face,
                    @CardEQID AS EventQuestionID,
                    @CardEQID AS ActiveEventQuestionID,
                    @C_RoundID AS RoundID,
                    @C_RoundID AS ActiveRoundID,
                    @C_SortIndex AS SortIndex,
                    @C_TopicName AS TopicName,
                    @C_Prompt AS Prompt,
                    @C_TypeCode AS TypeCode,
                    @C_TimeSec AS TimeSec,
                    JSON_QUERY(@C_AnswersJson) AS Answers,
                    JSON_QUERY(@C_MatchesJson) AS Matches,
                    JSON_QUERY(@C_CategoriesJson) AS Categories,
                    JSON_QUERY(@C_OptionsJson) AS Options,
                    @C_ImageKey AS ImageKey,
                    @C_ImageUrl AS ImageUrl,
                    @C_AudioKey AS AudioKey,
                    @C_AudioUrl AS AudioUrl,
                    @C_MediaUrl AS MediaUrl,
                    'active' AS QuestionStatus,
                    @C_StartedAt AS StartedAtUtc,
                    @C_AnswerStartedAt AS AnswerStartedAtUtc,
                    @C_ClockPaused AS ClockPaused,
                    @C_ClockPaused AS Hold,
                    @C_ClockLeftMs AS ClockLeftMs,
                    0 AS AnswerCount,
                    @NextStateVersion AS StateVersion
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );

            UPDATE [OP].[tblEventSettings]
            SET Screen = 'question', ScreenJson = @CardInnerJson, UpdatedAtUtc = @Now
            WHERE EventID = @EventID;

            IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = @EventID)
                UPDATE [OP].[DisplayCast] SET Face = 'question', PayloadJson = @CardInnerJson, StateVersion = @NextStateVersion, UpdatedAtUtc = @Now WHERE EventID = @EventID;
            ELSE
                INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc) VALUES (@EventID, 'question', @CardInnerJson, @NextStateVersion, @Now);

            SET @OutPing = (
                SELECT
                    @Action AS Action,
                    @EventID AS EventID,
                    'question' AS Screen,
                    'question' AS Face,
                    @CardEQID AS EventQuestionID,
                    @CardEQID AS ActiveEventQuestionID,
                    @C_RoundID AS RoundID,
                    @C_RoundID AS ActiveRoundID,
                    @C_SortIndex AS SortIndex,
                    @C_TopicName AS TopicName,
                    @C_Prompt AS Prompt,
                    @C_TypeCode AS TypeCode,
                    @C_TimeSec AS TimeSec,
                    JSON_QUERY(@C_AnswersJson) AS Answers,
                    JSON_QUERY(@C_MatchesJson) AS Matches,
                    JSON_QUERY(@C_CategoriesJson) AS Categories,
                    JSON_QUERY(@C_OptionsJson) AS Options,
                    @C_ImageKey AS ImageKey,
                    @C_ImageUrl AS ImageUrl,
                    @C_AudioKey AS AudioKey,
                    @C_AudioUrl AS AudioUrl,
                    @C_MediaUrl AS MediaUrl,
                    'active' AS QuestionStatus,
                    @C_StartedAt AS StartedAtUtc,
                    @C_AnswerStartedAt AS AnswerStartedAtUtc,
                    @C_ClockPaused AS ClockPaused,
                    @C_ClockPaused AS Hold,
                    @C_ClockLeftMs AS ClockLeftMs,
                    0 AS AnswerCount,
                    @NextStateVersion AS StateVersion,
                    JSON_QUERY(@CardInnerJson) AS Payload
                FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES
            );
        END

        -- §5.1: Minden Op.* ping mind a 4 csoportba megy (gamer, gamemaster, organizer, display)
        IF @OutPing IS NOT NULL
        BEGIN
            INSERT INTO @SignalRTargets (TargetGroup, EventName, CustomPayload) VALUES
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamer', @Action, @OutPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_gamemaster', @Action, @OutPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_organizer', @Action, @OutPing),
                ('event_' + CAST(@EventID AS VARCHAR) + '_display', @Action, @OutPing);
        END

        UPDATE [OP].[tblEventSettings] SET StateVersion = ISNULL(StateVersion, 0) + 1 WHERE EventID = @EventID;

        COMMIT TRANSACTION;

        SELECT 1 AS ReturnValue, @ReturnDesc AS ReturnDescription, @ResultJson AS ResultJson;
        SELECT TargetGroup, EventName, CustomPayload AS PayloadJson FROM @SignalRTargets;
        SELECT ConnectionId, RoleGroup FROM @DisconnectConns;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        SELECT -1 AS ReturnValue, ERROR_MESSAGE() AS ReturnDescription, CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
    END CATCH
END
GO
