/*
  Safe rollback verification script for OP.spChangeGame Action = 'Op.ResetEvent'.
  SAFETY:
    - Refuses to run on any DB other than eventjoy-apptest.
    - NEVER touches any real event: creates a synthetic disposable event inside a transaction and ALWAYS rolls back.
*/
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;

IF DB_NAME() != N'eventjoy-apptest'
BEGIN
    THROW 51000, N'SAFETY ABORT: Test_Op_ResetEvent_Rollback.sql may ONLY run on eventjoy-apptest!', 1;
END

DECLARE @Now DATETIMEOFFSET = TODATETIMEOFFSET(SYSUTCDATETIME(), 0);
DECLARE @NowUtc DATETIME2 = SYSUTCDATETIME();

DECLARE @OpEventTypeID BIGINT = (SELECT TOP 1 id FROM [EJ].[tblEventType] WHERE OPFlg = 1 ORDER BY id);
DECLARE @QmRoleID BIGINT = (SELECT TOP 1 id FROM [EJ].[tblRole] WHERE id = 7 OR RoleTypeID = 2 ORDER BY id);
DECLARE @PlayerRoleID BIGINT = (SELECT TOP 1 id FROM [EJ].[tblRole] WHERE RoleTypeID NOT IN (1, 2) AND id != 7 ORDER BY id);
DECLARE @QmUserID BIGINT = (SELECT TOP 1 id FROM [EJ].[tblUser] ORDER BY id);
DECLARE @PlayerUserID BIGINT = (SELECT TOP 1 id FROM [EJ].[tblUser] WHERE id != @QmUserID ORDER BY id);
DECLARE @Kabala1 INT = (SELECT TOP 1 id FROM [OP].[tblKabala] WHERE ActiveFlg = 1 ORDER BY id);
DECLARE @Kabala2 INT = (SELECT TOP 1 id FROM [OP].[tblKabala] WHERE ActiveFlg = 1 AND id != @Kabala1 ORDER BY id);
DECLARE @QuestionID INT = (SELECT TOP 1 id FROM [OP].[tblQuestion] WHERE ActiveFlg = 1 ORDER BY id);
DECLARE @MainQuizTypeID INT = (SELECT TOP 1 id FROM [OP].[tblRoundType] WHERE Code = 'main_quiz');
DECLARE @ExtraTypeID INT = (SELECT TOP 1 id FROM [OP].[tblRoundType] WHERE Code = 'manual_display');
DECLARE @ActiveStatusID INT = (SELECT TOP 1 id FROM [OP].[tblRoundStatus] WHERE Code = 'active');
DECLARE @ClosedStatusID INT = (SELECT TOP 1 id FROM [OP].[tblRoundStatus] WHERE Code = 'closed');
DECLARE @PendingStatusID INT = (SELECT TOP 1 id FROM [OP].[tblRoundStatus] WHERE Code = 'pending');
DECLARE @PenaltyTypeID INT = (SELECT TOP 1 id FROM [OP].[tblPenaltyType] ORDER BY id);

IF @OpEventTypeID IS NULL OR @QmRoleID IS NULL OR @PlayerRoleID IS NULL OR @QmUserID IS NULL OR @PlayerUserID IS NULL
   OR @Kabala1 IS NULL OR @Kabala2 IS NULL OR @QuestionID IS NULL OR @PendingStatusID IS NULL
BEGIN
    THROW 51001, N'Missing master data prerequisites in eventjoy-apptest.', 1;
END

PRINT N'=== CASE 1: Non-QM player rejected (Confirm=RESET) ===';
BEGIN TRANSACTION;
BEGIN
    INSERT INTO [EJ].[tblEvent] (EventTypeID, EventStatusID, Title, StartAtUtc, CreatedByUserID)
    VALUES (@OpEventTypeID, 1, N'__TEST_OP_RESET_CASE1__', @Now, @QmUserID);
    DECLARE @E1 BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventRole] (EventID, RoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E1, @PlayerRoleID, 1, @Now, @Now);
    DECLARE @ER1 BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventUser] (EventID, UserID, EventRoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E1, @PlayerUserID, @ER1, 1, @Now, @Now);

    DECLARE @J1 NVARCHAR(MAX) = N'{"EventID":' + CAST(@E1 AS NVARCHAR(20)) + N',"Action":"Op.ResetEvent","Payload":{"Confirm":"RESET"}}';
    -- Expect ReturnValue = -1 (permission denied); spChangeGame CATCH rolls back the transaction (Msg 266 expected under outer test txn).
    BEGIN TRY
        EXEC [OP].[spChangeGame] @Json = @J1, @UserID = @PlayerUserID, @EventID = @E1, @Action = N'Op.ResetEvent';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() != 266 THROW;
    END CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    IF EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @E1) THROW 51011, N'FAIL CASE 1: synthetic event not rolled back', 1;
END

PRINT N'=== CASE 2: QM with lowercase confirm ("reset") rejected ===';
BEGIN TRANSACTION;
BEGIN
    INSERT INTO [EJ].[tblEvent] (EventTypeID, EventStatusID, Title, StartAtUtc, CreatedByUserID)
    VALUES (@OpEventTypeID, 1, N'__TEST_OP_RESET_CASE2__', @Now, @QmUserID);
    DECLARE @E2 BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventRole] (EventID, RoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E2, @QmRoleID, 1, @Now, @Now);
    DECLARE @ER2 BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventUser] (EventID, UserID, EventRoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E2, @QmUserID, @ER2, 1, @Now, @Now);

    DECLARE @J2 NVARCHAR(MAX) = N'{"EventID":' + CAST(@E2 AS NVARCHAR(20)) + N',"Action":"Op.ResetEvent","Payload":{"Confirm":"reset"}}';
    -- Expect ReturnValue = -1 (case-sensitive confirm failure); spChangeGame CATCH rolls back.
    BEGIN TRY
        EXEC [OP].[spChangeGame] @Json = @J2, @UserID = @QmUserID, @EventID = @E2, @Action = N'Op.ResetEvent';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() != 266 THROW;
    END CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    IF EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @E2) THROW 51012, N'FAIL CASE 2: synthetic event not rolled back', 1;
END

PRINT N'=== CASE 3: QM with missing confirm ({}) rejected ===';
BEGIN TRANSACTION;
BEGIN
    INSERT INTO [EJ].[tblEvent] (EventTypeID, EventStatusID, Title, StartAtUtc, CreatedByUserID)
    VALUES (@OpEventTypeID, 1, N'__TEST_OP_RESET_CASE3__', @Now, @QmUserID);
    DECLARE @E3 BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventRole] (EventID, RoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E3, @QmRoleID, 1, @Now, @Now);
    DECLARE @ER3 BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventUser] (EventID, UserID, EventRoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E3, @QmUserID, @ER3, 1, @Now, @Now);

    DECLARE @J3 NVARCHAR(MAX) = N'{"EventID":' + CAST(@E3 AS NVARCHAR(20)) + N',"Action":"Op.ResetEvent","Payload":{}}';
    BEGIN TRY
        EXEC [OP].[spChangeGame] @Json = @J3, @UserID = @QmUserID, @EventID = @E3, @Action = N'Op.ResetEvent';
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() != 266 THROW;
    END CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    IF EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @E3) THROW 51013, N'FAIL CASE 3: synthetic event not rolled back', 1;
END

PRINT N'=== CASE 4: Full positive Op.ResetEvent (Confirm=RESET) inside outer transaction + ROLLBACK ===';
BEGIN TRANSACTION;
BEGIN TRY
    -- Snapshot global all-time stats BEFORE
    DECLARE @QSubBefore INT, @QCorBefore INT, @BackupCntBefore INT;
    SELECT @QSubBefore = SubmittedTotal, @QCorBefore = CorrectTotal FROM [OP].[tblQuestion] WHERE id = @QuestionID;
    SELECT @BackupCntBefore = COUNT(*) FROM [OP].[tblQuestionStatsSeedBackup];

    -- Create synthetic event + roles + users
    INSERT INTO [EJ].[tblEvent] (EventTypeID, EventStatusID, Title, StartAtUtc, CreatedByUserID)
    VALUES (@OpEventTypeID, 1, N'__TEST_OP_RESET_CASE4__', @Now, @QmUserID);
    DECLARE @E4 BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventRole] (EventID, RoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E4, @QmRoleID, 1, @Now, @Now);
    DECLARE @ER4_Qm BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventRole] (EventID, RoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E4, @PlayerRoleID, 1, @Now, @Now);
    DECLARE @ER4_Pl BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventUser] (EventID, UserID, EventRoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E4, @QmUserID, @ER4_Qm, 1, @Now, @Now);
    DECLARE @EU_Qm BIGINT = SCOPE_IDENTITY();

    INSERT INTO [EJ].[tblEventUser] (EventID, UserID, EventRoleID, ActiveFlg, createdAt, updatedAt)
    VALUES (@E4, @PlayerUserID, @ER4_Pl, 1, @Now, @Now);
    DECLARE @EU_Pl BIGINT = SCOPE_IDENTITY();

    -- EventSettings (dirty live state + config)
    INSERT INTO [OP].[tblEventSettings] (EventID, DeskCountHint, MaxTeamSize, PlannedDurationMin, ShadowAwardFlg, CurrentFlg, StateVersion, PlayerFace, AnswerStartedAtUtc, Screen, ScreenJson, CreatedAtUtc, UpdatedAtUtc)
    VALUES (@E4, 6, 5, 90, 1, 0, 10, N'results', @NowUtc, N'question', N'{"Screen":"question"}', @Now, @Now);

    -- DisplayCast + DisplayBoard + BonusProof
    INSERT INTO [OP].[DisplayCast] (EventID, Face, PayloadJson, StateVersion, UpdatedAtUtc)
    VALUES (CAST(@E4 AS INT), N'question', N'{"Face":"question"}', 10, @Now);

    -- Fixed Kabala teams (2 teams) + 1 active player member
    INSERT INTO [OP].[tblTeam] (EventID, KabalaID, ActiveFlg, CreatedAtUtc, UpdatedAtUtc)
    VALUES (@E4, @Kabala1, 1, @Now, @Now);
    DECLARE @T1 INT = SCOPE_IDENTITY();

    INSERT INTO [OP].[tblTeam] (EventID, KabalaID, ActiveFlg, CreatedAtUtc, UpdatedAtUtc)
    VALUES (@E4, @Kabala2, 1, @Now, @Now);
    DECLARE @T2 INT = SCOPE_IDENTITY();

    INSERT INTO [OP].[tblTeamMember] (TeamID, EventUserID, ActiveFlg, LastSeenUtc)
    VALUES (@T1, @EU_Pl, 1, @NowUtc);

    INSERT INTO [OP].[tblDisplayBoard] (EventID, Board, TeamID, DisplayedPoints, ActiveFlg, PreviousPoints)
    VALUES (@E4, N'main', @T1, 25, 1, 10);

    INSERT INTO [OP].[tblBonusProof] (EventID, EventUserID, Platform, MediaUrl, StatusID)
    VALUES (@E4, @EU_Pl, N'instagram', N'https://example.com/proof.jpg', 0);

    -- 2 Rounds (1 main_quiz active, 1 manual_display closed)
    INSERT INTO [OP].[tblRound] (EventID, TopicID, Mode, RoundStatusID, SortIndex, ActiveFlg, CreatedAtUtc, UpdatedAtUtc, RoundTypeID, TipEnabled)
    VALUES (@E4, NULL, N'quiz', @ActiveStatusID, 1, 1, @Now, @Now, @MainQuizTypeID, 0);
    DECLARE @R1 INT = SCOPE_IDENTITY();

    INSERT INTO [OP].[tblRound] (EventID, TopicID, Mode, RoundStatusID, SortIndex, ActiveFlg, CreatedAtUtc, UpdatedAtUtc, RoundTypeID, TipEnabled)
    VALUES (@E4, NULL, N'extra', @ClosedStatusID, 2, 1, @Now, @Now, @ExtraTypeID, 1);
    DECLARE @R2 INT = SCOPE_IDENTITY();

    -- 2 EventQuestions (dirty stats + SyncFlg = 1)
    INSERT INTO [OP].[tblEventQuestion] (EventID, RoundID, QuestionID, SortIndex, StatusCode, StartedAtUtc, AnswerStartedAtUtc, StoppedAtUtc, TimeSec, ActiveFlg, CreatedAtUtc, UpdatedAtUtc, ClockPaused, ClockLeftMs, MosaicTipEventUserID, MosaicTipTeamID, SubmittedTotal, CorrectTotal, ReactHeart, ReactLaugh, ReactFire, ReactSad, ReactPoop, FastestElapsedSec, FastestNickname, FastestTeamName, SyncFlg)
    VALUES (@E4, @R1, @QuestionID, 1, N'stopped', @Now, @NowUtc, @Now, 20, 1, @Now, @Now, 1, 4500, @EU_Pl, @T1, 5, 3, 2, 1, 1, 0, 1, 1.25, N'Tester', N'Ződrobi', 1);
    DECLARE @EQ1 INT = SCOPE_IDENTITY();

    INSERT INTO [OP].[tblEventQuestion] (EventID, RoundID, QuestionID, SortIndex, StatusCode, StartedAtUtc, AnswerStartedAtUtc, StoppedAtUtc, TimeSec, ActiveFlg, CreatedAtUtc, UpdatedAtUtc, ClockPaused, ClockLeftMs, SubmittedTotal, CorrectTotal, SyncFlg)
    VALUES (@E4, @R2, @QuestionID, 1, N'active', @Now, @NowUtc, NULL, 30, 1, @Now, @Now, 0, 12000, 2, 1, 1);
    DECLARE @EQ2 INT = SCOPE_IDENTITY();

    UPDATE [OP].[tblRound] SET FocusedEventQuestionID = @EQ1 WHERE id = @R1;
    UPDATE [OP].[tblRound] SET FocusedEventQuestionID = @EQ2 WHERE id = @R2;

    -- Answers + AnswerItems
    INSERT INTO [OP].[tblAnswer] (EventQuestionID, EventUserID, ReceivedAtUtc, ActiveFlg, CorrectFlg, Ratio, ElapsedMs)
    VALUES (@EQ1, @EU_Pl, @Now, 1, 1, 1.0000, 1250);
    DECLARE @Ans1 INT = SCOPE_IDENTITY();

    INSERT INTO [OP].[tblAnswerItem] (AnswerID, TextValue) VALUES (@Ans1, N'TestAnswer');

    -- Scores + Penalties + Recap + Reactions
    INSERT INTO [OP].[tblQuestionScore] (EventQuestionID, TeamID, RawS, C, W, SpeedT) VALUES (@EQ1, @T1, 10, 1, 0, 1.25);
    INSERT INTO [OP].[tblShadowScore] (EventQuestionID, EventUserID, S) VALUES (@EQ1, @EU_Pl, 10);
    INSERT INTO [OP].[tblRoundScore] (RoundID, TeamID, RawSSum, Place, F) VALUES (@R1, @T1, 10, 1, 10);
    INSERT INTO [OP].[tblShadowRoundScore] (RoundID, EventUserID, RawSSum, Place, F) VALUES (@R1, @EU_Pl, 10, 1, 10);
    INSERT INTO [OP].[tblPenalty] (EventID, TeamID, Points, CreatedAtUtc, ActiveFlg, UpdatedAtUtc, PenaltyTypeID, EventUserID)
    VALUES (@E4, @T1, 5, @Now, 1, @Now, @PenaltyTypeID, @EU_Pl);

    INSERT INTO [OP].[tblEventQuestionRecap] (EventQuestionID, EventID, AnsweredCount, CorrectCount, RosterCount, GlobalAnsweredTotal, GlobalCorrectTotal, GlobalCorrectPct, ComputedAtUtc, StateVersion)
    VALUES (@EQ1, @E4, 1, 1, 1, 10, 5, 50.0, @Now, 10);

    INSERT INTO [OP].[tblQuestionReaction] (EventQuestionID, EventUserID, Glyph, CreatedAtUtc, ActiveFlg)
    VALUES (@EQ1, @EU_Pl, N'❤️', @Now, 1);

    INSERT INTO [OP].[tblQuestionReactionLog] (EventQuestionID, EventUserID, Glyph, ReactionKey, CreatedAtUtc)
    VALUES (@EQ1, @EU_Pl, N'❤️', N'heart', @Now);

    -- Connections (1 gamer + 1 display) + DisplayToken
    INSERT INTO [PTA].[tblEventDisplayToken] (EventID, Module, Pin, Token, ExpiresAtUtc, ActiveFlg, TokenActiveFlg, ConnectedAtUtc, LastSeenUtc)
    VALUES (CAST(@E4 AS INT), N'op', '9999', N'test_reset_tok_' + CAST(@E4 AS NVARCHAR(20)), DATEADD(HOUR, 4, @Now), 1, 1, @NowUtc, @NowUtc);
    DECLARE @DispID INT = SCOPE_IDENTITY();

    INSERT INTO [OP].[tblClientConnection] (EventID, ConnectionId, RoleGroup, UserID, EventUserID, DisplayID, ConnectedAtUtc, LastSeenUtc, ActiveFlg)
    VALUES
        (@E4, N'conn-gamer-' + CAST(@E4 AS NVARCHAR(20)), 'gamer', @PlayerUserID, @EU_Pl, NULL, @NowUtc, @NowUtc, 1),
        (@E4, N'conn-display-' + CAST(@E4 AS NVARCHAR(20)), 'display', NULL, NULL, @DispID, @NowUtc, @NowUtc, 1);

    -- Execute Op.ResetEvent!
    DECLARE @J4 NVARCHAR(MAX) = N'{"EventID":' + CAST(@E4 AS NVARCHAR(20)) + N',"Action":"Op.ResetEvent","Payload":{"Confirm":"RESET"}}';
    EXEC [OP].[spChangeGame] @Json = @J4, @UserID = @QmUserID, @EventID = @E4, @Action = N'Op.ResetEvent';

    -- ASSERTIONS
    IF EXISTS (SELECT 1 FROM [OP].[tblAnswer] WHERE EventQuestionID IN (@EQ1, @EQ2)) THROW 51101, N'FAIL: tblAnswer not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblAnswerItem] WHERE AnswerID = @Ans1) THROW 51102, N'FAIL: tblAnswerItem not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblQuestionScore] WHERE EventQuestionID IN (@EQ1, @EQ2)) THROW 51103, N'FAIL: tblQuestionScore not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblShadowScore] WHERE EventQuestionID IN (@EQ1, @EQ2)) THROW 51104, N'FAIL: tblShadowScore not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblRoundScore] WHERE RoundID IN (@R1, @R2)) THROW 51105, N'FAIL: tblRoundScore not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblShadowRoundScore] WHERE RoundID IN (@R1, @R2)) THROW 51106, N'FAIL: tblShadowRoundScore not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblEventQuestionRecap] WHERE EventID = @E4) THROW 51107, N'FAIL: tblEventQuestionRecap not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblQuestionReaction] WHERE EventQuestionID IN (@EQ1, @EQ2)) THROW 51108, N'FAIL: tblQuestionReaction not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblQuestionReactionLog] WHERE EventQuestionID IN (@EQ1, @EQ2)) THROW 51109, N'FAIL: tblQuestionReactionLog not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblPenalty] WHERE EventID = @E4 AND ActiveFlg = 1) THROW 51110, N'FAIL: tblPenalty still active', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblBonusProof] WHERE EventID = @E4) THROW 51111, N'FAIL: tblBonusProof not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[tblDisplayBoard] WHERE EventID = @E4) THROW 51112, N'FAIL: tblDisplayBoard not cleared', 1;
    IF EXISTS (SELECT 1 FROM [OP].[DisplayCast] WHERE EventID = CAST(@E4 AS INT)) THROW 51113, N'FAIL: DisplayCast not cleared', 1;

    IF EXISTS (
        SELECT 1 FROM [OP].[tblEventSettings]
        WHERE EventID = @E4
          AND (ISNULL(Screen, N'') != N'idle'
            OR ISNULL(PlayerFace, N'') != N'idle'
            OR ScreenJson IS NOT NULL
            OR AnswerStartedAtUtc IS NOT NULL
            OR StateVersion != 11
            OR DeskCountHint != 6
            OR MaxTeamSize != 5)
    ) THROW 51114, N'FAIL: tblEventSettings state/config mismatch', 1;

    IF EXISTS (
        SELECT 1 FROM [OP].[tblEventQuestion]
        WHERE EventID = @E4
          AND (StatusCode != 'pending' OR SyncFlg != 0 OR SubmittedTotal != 0 OR CorrectTotal != 0
               OR ReactHeart != 0 OR ClockPaused != 0 OR ClockLeftMs IS NOT NULL
               OR StartedAtUtc IS NOT NULL OR AnswerStartedAtUtc IS NOT NULL OR StoppedAtUtc IS NOT NULL
               OR MosaicTipEventUserID IS NOT NULL OR MosaicTipTeamID IS NOT NULL)
    ) THROW 51115, N'FAIL: tblEventQuestion not reset', 1;

    IF EXISTS (
        SELECT 1 FROM [OP].[tblRound]
        WHERE EventID = @E4 AND (RoundStatusID != @PendingStatusID OR FocusedEventQuestionID IS NOT NULL)
    ) THROW 51116, N'FAIL: tblRound not reset', 1;

    IF (SELECT COUNT(*) FROM [OP].[tblTeam] WHERE EventID = @E4 AND ActiveFlg = 1) != 2
        THROW 51117, N'FAIL: fixed OP.tblTeam rows should be preserved', 1;

    IF EXISTS (SELECT 1 FROM [OP].[tblTeamMember] WHERE TeamID IN (@T1, @T2) AND (ActiveFlg = 1 OR LastSeenUtc IS NOT NULL))
        THROW 51118, N'FAIL: tblTeamMember not cleared', 1;

    IF (SELECT COUNT(*) FROM [EJ].[tblEventUser] WHERE EventID = @E4 AND ActiveFlg = 1) != 2
        THROW 51119, N'FAIL: EJ.tblEventUser must NOT be touched', 1;

    IF EXISTS (SELECT 1 FROM [OP].[tblClientConnection] WHERE EventID = @E4 AND RoleGroup IN ('gamer', 'display'))
        THROW 51120, N'FAIL: tblClientConnection not cleared', 1;

    IF EXISTS (SELECT 1 FROM [PTA].[tblEventDisplayToken] WHERE EventID = CAST(@E4 AS INT) AND Module = 'op' AND TokenActiveFlg = 1)
        THROW 51121, N'FAIL: PTA.tblEventDisplayToken not deactivated', 1;

    DECLARE @QSubAfter INT, @QCorAfter INT, @BackupCntAfter INT;
    SELECT @QSubAfter = SubmittedTotal, @QCorAfter = CorrectTotal FROM [OP].[tblQuestion] WHERE id = @QuestionID;
    SELECT @BackupCntAfter = COUNT(*) FROM [OP].[tblQuestionStatsSeedBackup];

    IF @QSubBefore != @QSubAfter OR @QCorBefore != @QCorAfter
        THROW 51122, N'FAIL: OP.tblQuestion all-time stats were modified!', 1;
    IF @BackupCntBefore != @BackupCntAfter
        THROW 51123, N'FAIL: OP.tblQuestionStatsSeedBackup was modified!', 1;

    PRINT N'ALL ASSERTIONS PASSED! Rolling back synthetic test event...';
    ROLLBACK TRANSACTION;
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
    THROW;
END CATCH

PRINT N'DONE: Rollback complete, DB completely untouched.';
GO
