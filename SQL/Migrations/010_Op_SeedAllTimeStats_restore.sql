SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- OlimPub (OP) ALL-TIME Question Statistics Seed — RESTORE
-- Migration: 010_Op_SeedAllTimeStats_restore.sql
--
-- Reverts 010_Op_SeedAllTimeStats.sql in a single transaction:
--   1. Restores all backed-up ALL-TIME statistics columns on [OP].[tblQuestion]
--      from [OP].[tblQuestionStatsSeedBackup].
--   2. Deletes all rows from [OP].[tblQuestionStatsSeedBackup] so the seed
--      can be re-applied cleanly later if needed.
--
-- Does NOT touch OP.tblEventQuestion, OP.tblQuestionReactionLog, or extra questions.
-- =============================================

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF OBJECT_ID(N'[OP].[tblQuestionStatsSeedBackup]', N'U') IS NULL
BEGIN
    PRINT N'WARNING: [OP].[tblQuestionStatsSeedBackup] does not exist. Nothing to restore.';
    RETURN;
END;

BEGIN TRY
    BEGIN TRAN;

    DECLARE @BackupCount INT = (
        SELECT COUNT(*) FROM [OP].[tblQuestionStatsSeedBackup]
    );

    IF @BackupCount = 0
    BEGIN
        COMMIT TRAN;
        PRINT N'WARNING: [OP].[tblQuestionStatsSeedBackup] is empty (0 rows). Nothing to restore.';
        RETURN;
    END;

    UPDATE q
    SET
        q.SubmittedTotal    = b.SubmittedTotal,
        q.CorrectTotal      = b.CorrectTotal,
        q.ReactHeart        = b.ReactHeart,
        q.ReactLaugh        = b.ReactLaugh,
        q.ReactFire         = b.ReactFire,
        q.ReactSad          = b.ReactSad,
        q.ReactPoop         = b.ReactPoop,
        q.FastestElapsedSec = b.FastestElapsedSec,
        q.FastestNickname   = b.FastestNickname,
        q.FastestTeamName   = b.FastestTeamName
    FROM [OP].[tblQuestion] q
    INNER JOIN [OP].[tblQuestionStatsSeedBackup] b
        ON b.QuestionID = q.id;

    DECLARE @RestoredCount INT = @@ROWCOUNT;

    DELETE FROM [OP].[tblQuestionStatsSeedBackup];

    COMMIT TRAN;

    PRINT N'OK: Restored ' + CAST(@RestoredCount AS NVARCHAR(20))
        + N' question(s) in [OP].[tblQuestion] from [OP].[tblQuestionStatsSeedBackup] and deleted '
        + CAST(@BackupCount AS NVARCHAR(20)) + N' backup row(s).';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRAN;
    THROW;
END CATCH;
GO
