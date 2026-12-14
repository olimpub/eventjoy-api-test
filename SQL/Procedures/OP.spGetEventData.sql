-- =============================================
-- Author:		EventJoy
-- Create date: 
-- Description:	V2 Refactored get event data (with Section 5 Question Card, Clock & Screen state)
-- =============================================
CREATE OR ALTER PROCEDURE [OP].[spGetEventData]
    @EventID BIGINT,
    @UserID BIGINT = NULL,
    @IsDisplay BIT = 0,
    @Scope NVARCHAR(32) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET QUOTED_IDENTIFIER ON;

    DECLARE @IsQM BIT = 0;
    DECLARE @IsOrg BIT = 0;
    DECLARE @IsPlayer BIT = 0;
    DECLARE @MyTeamID INT = NULL;
    DECLARE @MyEventUserID BIGINT = NULL;

    IF @UserID IS NULL
    BEGIN
        SET @IsDisplay = 1;
    END
    ELSE
    BEGIN
        SELECT
            @IsOrg = CAST(MAX(CASE WHEN r.RoleTypeID = 1 THEN 1 ELSE 0 END) AS BIT),
            @IsQM = CAST(MAX(CASE WHEN r.id = 7 OR r.RoleTypeID = 2 THEN 1 ELSE 0 END) AS BIT),
            @MyEventUserID = MAX(eu.id)
        FROM [EJ].[tblEventUser] eu
        LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
        LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
        WHERE eu.EventID = @EventID AND eu.UserID = @UserID AND eu.ActiveFlg = 1;

        SET @IsOrg = ISNULL(@IsOrg, 0);
        SET @IsQM = ISNULL(@IsQM, 0);

        IF @MyEventUserID IS NOT NULL
        BEGIN
            SET @IsPlayer = 1;
            SELECT TOP 1 @MyTeamID = TeamID FROM [OP].[tblTeamMember] WHERE EventUserID = @MyEventUserID AND ActiveFlg = 1;
        END
    END

    DECLARE @BlobBaseUrl NVARCHAR(200) = N'https://eventjoyteststorage.blob.core.windows.net/op-media/' + CAST(@EventID AS NVARCHAR(20)) + N'/';

    -- Dataset: OpSettings
    SELECT 'OpSettings' AS DatasetName;
    SELECT 
        es.DeskCountHint, es.MaxTeamSize, es.PlannedDurationMin, es.ShadowAwardFlg, es.CurrentFlg, es.StateVersion,
        CAST(CASE WHEN @IsQM = 1 OR @IsOrg = 1 THEN 1 ELSE 0 END AS BIT) AS _IsPrivileged,
        (SELECT TopicID FROM [OP].[tblEventSettingTopic] WHERE EventID = @EventID FOR JSON PATH) AS TopicIdsJson,
        CAST('[]' AS NVARCHAR(MAX)) AS ExtraGameIdsJson
    FROM [OP].[tblEventSettings] es 
    WHERE es.EventID = @EventID;

    -- Dataset: OpTeams
    SELECT 'OpTeams' AS DatasetName;
    SELECT 
        t.id, t.EventID, t.KabalaID, k.Name,
        (SELECT TOP 1 a.BlobUrl FROM [OP].[tblKabalaAsset] a WHERE a.KabalaID = k.id AND a.Slot = 'profile' AND a.ActiveFlg = 1) AS ImageUrl,
        (SELECT COUNT(*) FROM [OP].[tblTeamMember] WHERE TeamID = t.id AND ActiveFlg = 1) AS MemberCount
    FROM [OP].[tblTeam] t
    JOIN [OP].[tblKabala] k ON t.KabalaID = k.id
    WHERE t.EventID = @EventID AND t.ActiveFlg = 1;

    -- Dataset: OpTeamMembers
    SELECT 'OpTeamMembers' AS DatasetName;
    SELECT 
        tm.TeamID,
        tm.EventUserID,
        u.Nickname,
        TODATETIMEOFFSET(tm.LastSeenUtc, 0) AS LastSeenUtc,
        CAST(CASE WHEN tm.LastSeenUtc IS NOT NULL AND tm.LastSeenUtc >= DATEADD(MINUTE, -3, SYSUTCDATETIME()) THEN 1 ELSE 0 END AS BIT) AS Online
    FROM [OP].[tblTeamMember] tm
    JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
    JOIN [EJ].[tblEventUser] eu ON tm.EventUserID = eu.id
    JOIN [EJ].[tblUser] u ON eu.UserID = u.id
    WHERE t.EventID = @EventID AND tm.ActiveFlg = 1
      AND (@IsQM = 1 OR @IsOrg = 1 OR @IsDisplay = 1 OR tm.TeamID = @MyTeamID);

    -- Dataset: OpRounds
    SELECT 'OpRounds' AS DatasetName;
    SELECT 
        r.id,
        r.EventID,
        r.TopicID,
        COALESCE(topR.Name, rt.Name, N'') AS TopicName,
        r.Mode,
        rs.Code AS StatusCode,
        r.SortIndex,
        rt.Code AS RoundTypeCode,
        r.TipEnabled
    FROM [OP].[tblRound] r
    JOIN [OP].[tblRoundStatus] rs ON r.RoundStatusID = rs.id
    JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
    LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
    WHERE r.EventID = @EventID AND r.ActiveFlg = 1;

    -- Dataset: OpEventQuestions
    -- QM/Organizer minden kérdést és megoldást megkap.
    -- Nem-QM/nem-Organizer (@IsQM = 0 ÉS @IsOrg = 0): soha nem kap pending kérdést és soha nem kap CorrectJson-t (a @Scope elhagyása sem kerüli meg).
    -- Könnyű módban (@Scope = 'live') játékos/kivetítő esetén kihagyjuk a teljes listát.
    IF @IsQM = 1 OR @IsOrg = 1 OR LOWER(ISNULL(@Scope, N'')) != N'live'
    BEGIN
        SELECT 'OpEventQuestions' AS DatasetName;
        SELECT 
            eq.id,
            eq.id AS EventQuestionID,
            eq.EventID,
            eq.RoundID,
            eq.QuestionID,
            eq.SortIndex,
            eq.StatusCode,
            TODATETIMEOFFSET(eq.StartedAtUtc, 0) AS StartedAtUtc,
            TODATETIMEOFFSET(eq.AnswerStartedAtUtc, 0) AS AnswerStartedAtUtc,
            TODATETIMEOFFSET(eq.StoppedAtUtc, 0) AS StoppedAtUtc,
            ISNULL(ans.AnswerCount, 0) AS AnswerCount,
            eq.TimeSec,
            eq.ClockPaused,
            eq.ClockLeftMs,
            q.Prompt,
            q.MediaUrl,
            q.ImageKey,
            q.AudioKey,
            qt.Code AS TypeCode,
            COALESCE(topR.Name, topQ.Name, rt.Name, N'') AS TopicName,
            CASE
                WHEN (@IsQM = 0 AND @IsOrg = 0 AND qt.Code IN ('freetext', 'no_options')) THEN NULL
                ELSE (SELECT id, ListType, Value, SortIndex FROM [OP].[tblQuestionOption] WHERE QuestionID = q.id ORDER BY SortIndex ASC, id ASC FOR JSON PATH)
            END AS OptionsJson,
            CASE 
                WHEN (@IsQM = 1 OR @IsOrg = 1)
                THEN (SELECT OptionID, MatchOptionID, SortIndex, TextValue FROM [OP].[tblQuestionCorrectAnswer] WHERE QuestionID = q.id FOR JSON PATH)
                ELSE NULL
            END AS CorrectJson
        FROM [OP].[tblEventQuestion] eq
        JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
        JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
        JOIN [OP].[tblRound] r ON eq.RoundID = r.id
        JOIN [OP].[tblRoundType] rt ON r.RoundTypeID = rt.id
        LEFT JOIN [OP].[tblTopic] topR ON r.TopicID = topR.id
        LEFT JOIN [OP].[tblTopic] topQ ON q.TopicID = topQ.id
        LEFT JOIN (
            SELECT EventQuestionID, COUNT(DISTINCT EventUserID) AS AnswerCount
            FROM [OP].[tblAnswer]
            WHERE ActiveFlg = 1
            GROUP BY EventQuestionID
        ) ans ON ans.EventQuestionID = eq.id
        WHERE r.EventID = @EventID
          AND eq.ActiveFlg = 1
          AND (@IsQM = 1 OR @IsOrg = 1 OR eq.StatusCode != 'pending');
    END

    -- Dataset: OpLive (1 sor)
    SELECT 'OpLive' AS DatasetName;
    SELECT TOP 1
        es.StateVersion,
        ISNULL(es.PlayerFace, '') AS PlayerFace,
        ISNULL(es.Screen, 'idle') AS Screen,
        ISNULL(es.Screen, 'idle') AS DisplayState,
        es.ScreenJson,
        rActive.id AS ActiveRoundID,
        eq.RoundID AS RoundID,
        eq.id AS ActiveEventQuestionID,
        eq.id AS FocusedEventQuestionID,
        eq.id AS EventQuestionID,
        eq.QuestionID AS QuestionID,
        eq.SortIndex AS ActiveQuestionSortIndex,
        eq.SortIndex AS SortIndex,
        eq.StatusCode AS QuestionStatus,
        (SELECT COUNT(DISTINCT EventUserID) FROM [OP].[tblAnswer] WHERE EventQuestionID = eq.id AND ActiveFlg = 1) AS AnswerCount,
        (SELECT COUNT(DISTINCT tm.EventUserID) FROM [OP].[tblTeamMember] tm JOIN [OP].[tblTeam] t ON tm.TeamID = t.id WHERE t.EventID = @EventID AND t.ActiveFlg = 1 AND tm.ActiveFlg = 1) AS RosterCount,
        TODATETIMEOFFSET(eq.StartedAtUtc, 0) AS StartedAtUtc,
        TODATETIMEOFFSET(COALESCE(eq.AnswerStartedAtUtc, es.AnswerStartedAtUtc), 0) AS AnswerStartedAtUtc,
        eq.TimeSec,
        TODATETIMEOFFSET(eq.StoppedAtUtc, 0) AS StoppedAtUtc,
        eq.ClockPaused,
        eq.ClockLeftMs,
        COALESCE(
            CASE WHEN ISJSON(dc.PayloadJson) = 1 THEN COALESCE(JSON_VALUE(dc.PayloadJson, '$.ClockPhase'), JSON_VALUE(dc.PayloadJson, '$.clockPhase')) ELSE NULL END,
            CASE WHEN eq.StatusCode = 'stopped' THEN N'done' WHEN eq.StatusCode = 'active' AND eq.ClockPaused = 1 THEN N'paused' WHEN eq.StatusCode = 'active' AND eq.ClockPaused = 0 THEN N'play' ELSE NULL END
        ) AS DisplayClockPhase,
        CASE WHEN rActive.id IS NOT NULL THEN (SELECT COUNT(*) FROM [OP].[tblEventQuestion] eqCnt WHERE eqCnt.RoundID = rActive.id AND eqCnt.ActiveFlg = 1) ELSE 0 END AS RoundQuestionCount,
        nxt.NextQuestionNo,
        nxt.NextTypeCode,
        -- Aktív kérdéslap mezők (§5.2) helyes válasz nélkül:
        q.Prompt,
        qt.Code AS TypeCode,
        COALESCE(topR.Name, topQ.Name, rt.Name, N'') AS TopicName,
        q.ImageKey,
        CASE WHEN q.ImageKey IS NOT NULL AND q.ImageKey != ''
             THEN CASE WHEN q.ImageKey LIKE 'http%' THEN q.ImageKey ELSE @BlobBaseUrl + q.ImageKey END
             ELSE q.MediaUrl
        END AS ImageUrl,
        q.AudioKey,
        CASE WHEN q.AudioKey IS NOT NULL AND q.AudioKey != ''
             THEN CASE WHEN q.AudioKey LIKE 'http%' THEN q.AudioKey ELSE @BlobBaseUrl + q.AudioKey END
             ELSE NULL
        END AS AudioUrl,
        q.MediaUrl,
        CASE WHEN eq.id IS NULL OR qt.Code IN ('freetext', 'no_options') THEN '[]'
             ELSE ISNULL((SELECT '[' + STRING_AGG('"' + STRING_ESCAPE(ISNULL(qo.Value, N''), 'json') + '"', ',') WITHIN GROUP (ORDER BY qo.SortIndex ASC, qo.id ASC) + ']' FROM [OP].[tblQuestionOption] qo WHERE qo.QuestionID = q.id AND qo.ListType IN ('options', 'left')), '[]')
        END AS AnswersJson,
        CASE WHEN eq.id IS NULL THEN '[]'
             ELSE ISNULL((SELECT '[' + STRING_AGG('"' + STRING_ESCAPE(ISNULL(qo.Value, N''), 'json') + '"', ',') WITHIN GROUP (ORDER BY qo.SortIndex ASC, qo.id ASC) + ']' FROM [OP].[tblQuestionOption] qo WHERE qo.QuestionID = q.id AND qo.ListType = 'right'), '[]')
        END AS MatchesJson,
        CASE WHEN eq.id IS NOT NULL AND qt.Code = 'category' THEN
             ISNULL((SELECT '[' + STRING_AGG('"' + STRING_ESCAPE(ISNULL(cat.Value, N''), 'json') + '"', ',') WITHIN GROUP (ORDER BY cat.MinSort ASC) + ']' FROM (SELECT qo.Value, MIN(qo.SortIndex) AS MinSort FROM [OP].[tblQuestionOption] qo WHERE qo.QuestionID = q.id AND qo.ListType = 'right' AND qo.Value IS NOT NULL AND LTRIM(RTRIM(qo.Value)) != '' GROUP BY qo.Value) cat), '[]')
             ELSE '[]'
        END AS CategoriesJson,
        CASE WHEN eq.id IS NULL OR qt.Code IN ('freetext', 'no_options') THEN NULL
             ELSE (SELECT id, ListType, Value, SortIndex FROM [OP].[tblQuestionOption] WHERE QuestionID = q.id ORDER BY SortIndex ASC, id ASC FOR JSON PATH)
        END AS _LiveOptionsJson,
        eq.MosaicTipEventUserID,
        eq.MosaicTipTeamID,
        ISNULL((SELECT TOP 1 uTip.Nickname FROM [EJ].[tblEventUser] euTip JOIN [EJ].[tblUser] uTip ON euTip.UserID = uTip.id WHERE euTip.id = eq.MosaicTipEventUserID), N'') AS MosaicTipName,
        ISNULL((SELECT TOP 1 kTip.Name FROM [OP].[tblTeam] tTip JOIN [OP].[tblKabala] kTip ON tTip.KabalaID = kTip.id WHERE tTip.id = eq.MosaicTipTeamID), N'') AS MosaicTipTeam,
        ISNULL((
            SELECT '[' + STRING_AGG(CAST(TeamID AS NVARCHAR(20)), ',') + ']'
            FROM (
                SELECT DISTINCT pOut.TeamID
                FROM [OP].[tblPenalty] pOut
                JOIN [OP].[tblPenaltyType] ptOut ON pOut.PenaltyTypeID = ptOut.id
                WHERE pOut.EventID = @EventID AND ptOut.Code = 'mozaik_wrong' AND pOut.ActiveFlg = 1 AND pOut.TeamID IS NOT NULL
            ) outTeams
        ), '[]') AS MosaicOutTeamIdsJson,
        NULL AS ExtraRunID,
        NULL AS ExtraGameId,
        NULL AS ActiveExtraQuestionID,
        NULL AS ExtraQuestionStatus,
        il.InterludeEventQuestionID,
        CAST(CASE WHEN myIlAns.AnswerID IS NOT NULL THEN 1 ELSE 0 END AS BIT) AS MyAnswerSubmitted,
        CAST(CASE
            WHEN myIlAns.AnswerID IS NOT NULL
            THEN CASE WHEN ISNULL(myIlAns.CorrectFlg, 0) = 1 AND (myIlAns.Ratio IS NULL OR myIlAns.Ratio >= 1.0000) THEN 1 ELSE 0 END
            ELSE NULL
        END AS BIT) AS MyAnswerCorrect,
        CAST(CASE WHEN myIlAns.AnswerID IS NOT NULL THEN myIlAns.Ratio ELSE NULL END AS DECIMAL(5,4)) AS MyAnswerRatio
    FROM [OP].[tblEventSettings] es
    LEFT JOIN [OP].[tblRound] rActive ON rActive.EventID = @EventID AND rActive.ActiveFlg = 1 AND rActive.RoundStatusID = (SELECT id FROM [OP].[tblRoundStatus] WHERE Code = 'active')
    LEFT JOIN [OP].[tblEventQuestion] eq ON eq.id = ISNULL(rActive.FocusedEventQuestionID, (
        SELECT TOP 1 id FROM [OP].[tblEventQuestion] 
        WHERE RoundID = rActive.id AND ActiveFlg = 1 
          AND (@IsQM = 1 OR @IsOrg = 1 OR StatusCode != 'pending')
        ORDER BY CASE WHEN StatusCode = 'active' THEN 0 WHEN StatusCode = 'pending' THEN 1 ELSE 2 END, SortIndex ASC
    )) AND (@IsQM = 1 OR @IsOrg = 1 OR eq.StatusCode != 'pending')
    LEFT JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
    LEFT JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
    LEFT JOIN [OP].[tblRoundType] rt ON rActive.RoundTypeID = rt.id
    LEFT JOIN [OP].[tblTopic] topR ON rActive.TopicID = topR.id
    LEFT JOIN [OP].[tblTopic] topQ ON q.TopicID = topQ.id
    LEFT JOIN [OP].[DisplayCast] dc ON dc.EventID = @EventID
    OUTER APPLY (
        SELECT TOP 1 eqNext.SortIndex AS NextQuestionNo, qtNext.Code AS NextTypeCode
        FROM [OP].[tblEventQuestion] eqNext
        JOIN [OP].[tblQuestion] qNext ON eqNext.QuestionID = qNext.id
        JOIN [OP].[tblQuestionType] qtNext ON qNext.QuestionTypeID = qtNext.id
        WHERE rActive.id IS NOT NULL AND eqNext.RoundID = rActive.id AND eqNext.ActiveFlg = 1 AND eqNext.StatusCode = 'pending'
        ORDER BY eqNext.SortIndex ASC, eqNext.id ASC
    ) nxt
    OUTER APPLY (
        SELECT
            CASE
                WHEN LOWER(LTRIM(RTRIM(ISNULL(es.Screen, N'')))) = N'interlude'
                 AND ISJSON(es.ScreenJson) = 1
                THEN COALESCE(
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(es.ScreenJson, '$.EventQuestionID'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(es.ScreenJson, '$.EventQuestionId'))), N'') AS INT),
                    TRY_CAST(NULLIF(LTRIM(RTRIM(JSON_VALUE(es.ScreenJson, '$.Payload.EventQuestionID'))), N'') AS INT)
                )
                ELSE NULL
            END AS InterludeEventQuestionID
    ) il
    OUTER APPLY (
        SELECT TOP 1
            a.id AS AnswerID,
            a.CorrectFlg,
            a.Ratio
        FROM [OP].[tblAnswer] a
        JOIN [OP].[tblEventQuestion] eqIl
          ON eqIl.id = a.EventQuestionID
         AND eqIl.EventID = @EventID
         AND eqIl.ActiveFlg = 1
        WHERE il.InterludeEventQuestionID IS NOT NULL
          AND @MyEventUserID IS NOT NULL
          AND a.EventQuestionID = il.InterludeEventQuestionID
          AND a.EventUserID = @MyEventUserID
          AND a.ActiveFlg = 1
        ORDER BY a.id DESC
    ) myIlAns
    WHERE es.EventID = @EventID;

    -- Dataset: DisplayCast (1 sor)
    SELECT 'DisplayCast' AS DatasetName;
    SELECT EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc FROM [OP].[DisplayCast] WHERE EventID = @EventID;

    -- Dataset: OpPenalties
    SELECT 'OpPenalties' AS DatasetName;
    SELECT
        p.id,
        p.EventID,
        p.TeamID,
        p.Points,
        p.PenaltyTypeID,
        CASE
            WHEN pt.Code = 'karaoke_pro' AND p.Points < 0 THEN 'manual_minus'
            WHEN pt.Code = 'karaoke_pro' THEN 'manual_plus'
            ELSE pt.Code
        END AS PenaltyTypeCode,
        p.UndoOfID,
        p.EventUserID,
        p.CreatedAtUtc
    FROM [OP].[tblPenalty] p
    LEFT JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
    WHERE p.EventID = @EventID
      AND p.ActiveFlg = 1
      AND ISNULL(pt.Code, '') != 'mozaik_wrong';
END
GO
