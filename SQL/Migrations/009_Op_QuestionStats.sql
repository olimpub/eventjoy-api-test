SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Olimpub (OP) Question Statistics (ALL-TIME & EVENT/NOW)
-- Migration: 009_Op_QuestionStats.sql
--
-- Adds parallel statistics columns to:
--   1. [OP].[tblQuestion]      (ALL-TIME aggregates per QuestionID)
--   2. [OP].[tblEventQuestion] (EVENT/NOW aggregates per EventQuestionID + SyncFlg)
-- Adds [OP].[tblQuestionReactionLog] so every Op.React tap is counted
-- without breaking the unique (EventQuestionID, EventUserID) UPSERT UX on [OP].[tblQuestionReaction].
--
-- Scope: normal quiz questions only (excludes tblQuestionType.Code = 'no_options'
-- and extra-game rounds / tblExtraQuestion).
-- =============================================

BEGIN TRAN;

-- =============================================
-- 1. ALL-TIME stats columns on [OP].[tblQuestion]
-- =============================================
IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'SubmittedTotal')
    ALTER TABLE [OP].[tblQuestion] ADD SubmittedTotal INT NOT NULL CONSTRAINT DF_OP_tblQuestion_SubmittedTotal DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'CorrectTotal')
    ALTER TABLE [OP].[tblQuestion] ADD CorrectTotal INT NOT NULL CONSTRAINT DF_OP_tblQuestion_CorrectTotal DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'ReactHeart')
    ALTER TABLE [OP].[tblQuestion] ADD ReactHeart INT NOT NULL CONSTRAINT DF_OP_tblQuestion_ReactHeart DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'ReactLaugh')
    ALTER TABLE [OP].[tblQuestion] ADD ReactLaugh INT NOT NULL CONSTRAINT DF_OP_tblQuestion_ReactLaugh DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'ReactFire')
    ALTER TABLE [OP].[tblQuestion] ADD ReactFire INT NOT NULL CONSTRAINT DF_OP_tblQuestion_ReactFire DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'ReactSad')
    ALTER TABLE [OP].[tblQuestion] ADD ReactSad INT NOT NULL CONSTRAINT DF_OP_tblQuestion_ReactSad DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'ReactPoop')
    ALTER TABLE [OP].[tblQuestion] ADD ReactPoop INT NOT NULL CONSTRAINT DF_OP_tblQuestion_ReactPoop DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'FastestElapsedSec')
    ALTER TABLE [OP].[tblQuestion] ADD FastestElapsedSec DECIMAL(8,3) NULL;

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'FastestNickname')
    ALTER TABLE [OP].[tblQuestion] ADD FastestNickname NVARCHAR(200) NULL;

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblQuestion]') AND name = 'FastestTeamName')
    ALTER TABLE [OP].[tblQuestion] ADD FastestTeamName NVARCHAR(200) NULL;

-- =============================================
-- 2. EVENT/NOW stats columns + SyncFlg on [OP].[tblEventQuestion]
-- =============================================
IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'SubmittedTotal')
    ALTER TABLE [OP].[tblEventQuestion] ADD SubmittedTotal INT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_SubmittedTotal DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'CorrectTotal')
    ALTER TABLE [OP].[tblEventQuestion] ADD CorrectTotal INT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_CorrectTotal DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'ReactHeart')
    ALTER TABLE [OP].[tblEventQuestion] ADD ReactHeart INT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_ReactHeart DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'ReactLaugh')
    ALTER TABLE [OP].[tblEventQuestion] ADD ReactLaugh INT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_ReactLaugh DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'ReactFire')
    ALTER TABLE [OP].[tblEventQuestion] ADD ReactFire INT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_ReactFire DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'ReactSad')
    ALTER TABLE [OP].[tblEventQuestion] ADD ReactSad INT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_ReactSad DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'ReactPoop')
    ALTER TABLE [OP].[tblEventQuestion] ADD ReactPoop INT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_ReactPoop DEFAULT (0);

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'FastestElapsedSec')
    ALTER TABLE [OP].[tblEventQuestion] ADD FastestElapsedSec DECIMAL(8,3) NULL;

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'FastestNickname')
    ALTER TABLE [OP].[tblEventQuestion] ADD FastestNickname NVARCHAR(200) NULL;

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'FastestTeamName')
    ALTER TABLE [OP].[tblEventQuestion] ADD FastestTeamName NVARCHAR(200) NULL;

IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID('[OP].[tblEventQuestion]') AND name = 'SyncFlg')
    ALTER TABLE [OP].[tblEventQuestion] ADD SyncFlg BIT NOT NULL CONSTRAINT DF_OP_tblEventQuestion_SyncFlg DEFAULT (0);

-- =============================================
-- 3. [OP].[tblQuestionReactionLog]
-- Append-only log so every Op.React counts without breaking
-- the unique (EventQuestionID, EventUserID) UPSERT on [OP].[tblQuestionReaction].
-- =============================================
IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE object_id = OBJECT_ID('[OP].[tblQuestionReactionLog]'))
BEGIN
    CREATE TABLE [OP].[tblQuestionReactionLog] (
        id               BIGINT IDENTITY(1,1) NOT NULL,
        EventQuestionID  INT                  NOT NULL,
        EventUserID      BIGINT               NULL,
        Glyph            NVARCHAR(16)         NOT NULL,
        ReactionKey      NVARCHAR(16)         NOT NULL, -- heart, laugh, fire, sad, poop
        CreatedAtUtc     DATETIMEOFFSET       NOT NULL CONSTRAINT DF_OP_tblQuestionReactionLog_CreatedAtUtc DEFAULT (SYSDATETIMEOFFSET()),
        CONSTRAINT PK_OP_tblQuestionReactionLog PRIMARY KEY CLUSTERED (id)
    );
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.indexes
    WHERE object_id = OBJECT_ID('[OP].[tblQuestionReactionLog]')
      AND name = 'IX_OP_tblQuestionReactionLog_Question_Key'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_OP_tblQuestionReactionLog_Question_Key
        ON [OP].[tblQuestionReactionLog] (EventQuestionID, ReactionKey);
END;

COMMIT;
GO
