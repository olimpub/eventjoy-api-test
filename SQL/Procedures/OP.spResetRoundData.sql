-- =============================================
-- Author:		EventJoy
-- Description:	Shared helper to reset OlimPub round play data (single round or all rounds of an event).
--              Used by OP.spChangeGame for Op.ResetRound (@RoundID IS NOT NULL) and Op.ResetEvent (@RoundID IS NULL).
--              Does NOT touch OP.tblQuestion all-time stats, OP.tblQuestionStatsSeedBackup,
--              EJ.tblEventUser, other events, or AP.* tables.
-- =============================================
CREATE OR ALTER PROCEDURE [OP].[spResetRoundData]
    @EventID BIGINT,
    @RoundID INT = NULL,
    @Now DATETIMEOFFSET = NULL,
    @RoundsAffected INT = 0 OUTPUT,
    @AnswersDeleted INT = 0 OUTPUT,
    @ScoresDeleted INT = 0 OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET QUOTED_IDENTIFIER ON;

    IF @Now IS NULL SET @Now = TODATETIMEOFFSET(SYSUTCDATETIME(), 0);
    SET @RoundsAffected = 0;
    SET @AnswersDeleted = 0;
    SET @ScoresDeleted = 0;

    DECLARE @PendingStID INT = (SELECT TOP 1 id FROM [OP].[tblRoundStatus] WHERE Code = N'pending');
    IF @PendingStID IS NULL
    BEGIN
        THROW 50040, N'Hiányzó OP.tblRoundStatus (pending) törzsadat.', 1;
    END

    DECLARE @TargetRounds TABLE (RoundID INT PRIMARY KEY);
    INSERT INTO @TargetRounds (RoundID)
    SELECT r.id
    FROM [OP].[tblRound] r
    WHERE r.EventID = @EventID
      AND (@RoundID IS NULL OR r.id = @RoundID);

    DECLARE @TargetEQ TABLE (EventQuestionID INT PRIMARY KEY);
    INSERT INTO @TargetEQ (EventQuestionID)
    SELECT DISTINCT eq.id
    FROM [OP].[tblEventQuestion] eq
    WHERE (@RoundID IS NULL AND (eq.EventID = @EventID OR eq.RoundID IN (SELECT RoundID FROM @TargetRounds)))
       OR (@RoundID IS NOT NULL AND eq.RoundID IN (SELECT RoundID FROM @TargetRounds));

    -- 1. Válaszok (AnswerItem -> Answer)
    DELETE ai
    FROM [OP].[tblAnswerItem] ai
    JOIN [OP].[tblAnswer] a ON ai.AnswerID = a.id
    JOIN @TargetEQ teq ON a.EventQuestionID = teq.EventQuestionID;

    DELETE a
    FROM [OP].[tblAnswer] a
    JOIN @TargetEQ teq ON a.EventQuestionID = teq.EventQuestionID;
    SET @AnswersDeleted = @@ROWCOUNT;

    -- 2. Pontok (QuestionScore, ShadowScore, RoundScore, ShadowRoundScore)
    DECLARE @DelCount INT = 0;

    DELETE qs
    FROM [OP].[tblQuestionScore] qs
    JOIN @TargetEQ teq ON qs.EventQuestionID = teq.EventQuestionID;
    SET @DelCount = @DelCount + @@ROWCOUNT;

    DELETE ss
    FROM [OP].[tblShadowScore] ss
    JOIN @TargetEQ teq ON ss.EventQuestionID = teq.EventQuestionID;
    SET @DelCount = @DelCount + @@ROWCOUNT;

    DELETE rs
    FROM [OP].[tblRoundScore] rs
    JOIN @TargetRounds tr ON rs.RoundID = tr.RoundID;
    SET @DelCount = @DelCount + @@ROWCOUNT;

    DELETE srs
    FROM [OP].[tblShadowRoundScore] srs
    JOIN @TargetRounds tr ON srs.RoundID = tr.RoundID;
    SET @DelCount = @DelCount + @@ROWCOUNT;

    -- 3. Recap és reakciók / logok
    IF OBJECT_ID('[OP].[tblEventQuestionRecap]', 'U') IS NOT NULL
    BEGIN
        DELETE rec
        FROM [OP].[tblEventQuestionRecap] rec
        WHERE rec.EventQuestionID IN (SELECT EventQuestionID FROM @TargetEQ)
           OR (@RoundID IS NULL AND rec.EventID = @EventID);
    END

    IF OBJECT_ID('[OP].[tblQuestionReaction]', 'U') IS NOT NULL
    BEGIN
        DELETE qr
        FROM [OP].[tblQuestionReaction] qr
        JOIN @TargetEQ teq ON qr.EventQuestionID = teq.EventQuestionID;
    END

    IF OBJECT_ID('[OP].[tblQuestionReactionLog]', 'U') IS NOT NULL
    BEGIN
        DELETE qrl
        FROM [OP].[tblQuestionReactionLog] qrl
        JOIN @TargetEQ teq ON qrl.EventQuestionID = teq.EventQuestionID;
    END

    -- 4. Büntetések / korrekciók inaktiválása
    IF @RoundID IS NULL
    BEGIN
        -- Teljes esemény reset: minden aktív penalty / bonus / korrekció nullázása
        UPDATE p
        SET p.ActiveFlg = 0,
            p.UpdatedAtUtc = @Now
        FROM [OP].[tblPenalty] p
        WHERE p.EventID = @EventID
          AND p.ActiveFlg = 1;
        SET @DelCount = @DelCount + @@ROWCOUNT;
    END
    ELSE
    BEGIN
        -- Egyedi forduló reset (Op.ResetRound meglévő logikája)
        UPDATE p
        SET p.ActiveFlg = 0,
            p.UpdatedAtUtc = @Now
        FROM [OP].[tblPenalty] p
        JOIN [OP].[tblPenaltyType] pt ON p.PenaltyTypeID = pt.id
        WHERE p.EventID = @EventID
          AND p.ActiveFlg = 1
          AND (
              pt.Code = 'mozaik_wrong'
              OR (
                  pt.Code IN ('mozaik_correct', 'karaoke_pro')
                  AND EXISTS (
                      SELECT 1
                      FROM [OP].[tblRound] rReset
                      JOIN [OP].[tblRoundType] rtReset ON rReset.RoundTypeID = rtReset.id
                      WHERE rReset.id = @RoundID
                        AND rReset.EventID = @EventID
                        AND rtReset.Code = 'manual_display'
                  )
              )
          );
        SET @DelCount = @DelCount + @@ROWCOUNT;
    END

    SET @ScoresDeleted = @DelCount;

    -- 5. EventQuestion állapot + statisztika nullázása, SyncFlg = 0 (tblQuestion all-time stats ÉRINTETLEN!)
    UPDATE eq
    SET eq.StatusCode = 'pending',
        eq.StartedAtUtc = NULL,
        eq.AnswerStartedAtUtc = NULL,
        eq.StoppedAtUtc = NULL,
        eq.ClockPaused = 0,
        eq.ClockLeftMs = NULL,
        eq.MosaicTipEventUserID = NULL,
        eq.MosaicTipTeamID = NULL,
        eq.SubmittedTotal = 0,
        eq.CorrectTotal = 0,
        eq.ReactHeart = 0,
        eq.ReactLaugh = 0,
        eq.ReactFire = 0,
        eq.ReactSad = 0,
        eq.ReactPoop = 0,
        eq.FastestElapsedSec = NULL,
        eq.FastestNickname = NULL,
        eq.FastestTeamName = NULL,
        eq.SyncFlg = 0,
        eq.UpdatedAtUtc = @Now
    FROM [OP].[tblEventQuestion] eq
    JOIN @TargetEQ teq ON eq.id = teq.EventQuestionID;

    -- 6. Fordulók visszaállítása pending állapotba, FocusedEventQuestionID NULL
    SELECT @RoundsAffected = COUNT(*)
    FROM [OP].[tblRound] r
    JOIN @TargetRounds tr ON r.id = tr.RoundID
    WHERE r.ActiveFlg = 1;

    UPDATE r
    SET r.RoundStatusID = @PendingStID,
        r.FocusedEventQuestionID = NULL,
        r.UpdatedAtUtc = @Now
    FROM [OP].[tblRound] r
    JOIN @TargetRounds tr ON r.id = tr.RoundID;
END
GO
