SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- Olimpub (OP) Question Recap & Reaction Tables
-- Migration: 002_Op_QuestionRecap_Reaction.sql
-- =============================================

BEGIN TRAN;

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'OP')
BEGIN
    EXEC('CREATE SCHEMA OP');
END;

-- =============================================
-- 1. OP.tblEventQuestionRecap
-- =============================================
IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE object_id = OBJECT_ID('[OP].[tblEventQuestionRecap]'))
BEGIN
    CREATE TABLE [OP].[tblEventQuestionRecap] (
        EventQuestionID      INT            NOT NULL,
        EventID              BIGINT         NOT NULL,
        AnsweredCount        INT            NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_AnsweredCount DEFAULT (0),
        CorrectCount         INT            NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_CorrectCount DEFAULT (0),
        RosterCount          INT            NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_RosterCount DEFAULT (0),
        FastestEventUserID   BIGINT         NULL,
        FastestNickname      NVARCHAR(200)  NULL,
        FastestTeamName      NVARCHAR(200)  NULL,
        FastestElapsedMs     INT            NULL,
        GlobalAnsweredTotal  INT            NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_GlobalAnsweredTotal DEFAULT (0),
        GlobalCorrectTotal   INT            NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_GlobalCorrectTotal DEFAULT (0),
        GlobalCorrectPct     DECIMAL(5,2)   NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_GlobalCorrectPct DEFAULT (0.00),
        NextEventQuestionID  INT            NULL,
        NextTypeCode         NVARCHAR(32)   NULL,
        NextTypeLabel        NVARCHAR(100)  NULL,
        ReactionSummaryJson  NVARCHAR(MAX)  NULL,
        ComputedAtUtc        DATETIMEOFFSET NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_ComputedAtUtc DEFAULT (SYSDATETIMEOFFSET()),
        StateVersion         BIGINT         NOT NULL CONSTRAINT DF_OP_tblEventQuestionRecap_StateVersion DEFAULT (0),
        CONSTRAINT PK_OP_tblEventQuestionRecap PRIMARY KEY CLUSTERED (EventQuestionID)
    );
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.indexes
    WHERE object_id = OBJECT_ID('[OP].[tblEventQuestionRecap]')
      AND name = 'IX_OP_tblEventQuestionRecap_EventID'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_OP_tblEventQuestionRecap_EventID
        ON [OP].[tblEventQuestionRecap] (EventID, ComputedAtUtc DESC);
END;

-- =============================================
-- 2. OP.tblQuestionReaction
-- Egy játékos = egy glyph / kérdés (utolsó érvényes)
-- =============================================
IF NOT EXISTS (SELECT 1 FROM sys.tables WHERE object_id = OBJECT_ID('[OP].[tblQuestionReaction]'))
BEGIN
    CREATE TABLE [OP].[tblQuestionReaction] (
        id               INT IDENTITY(1,1) NOT NULL,
        EventQuestionID  INT               NOT NULL,
        EventUserID      BIGINT            NOT NULL,
        Glyph            NVARCHAR(16)      NOT NULL,
        CreatedAtUtc     DATETIMEOFFSET    NOT NULL CONSTRAINT DF_OP_tblQuestionReaction_CreatedAtUtc DEFAULT (SYSDATETIMEOFFSET()),
        ActiveFlg        BIT               NOT NULL CONSTRAINT DF_OP_tblQuestionReaction_ActiveFlg DEFAULT (1),
        CONSTRAINT PK_OP_tblQuestionReaction PRIMARY KEY CLUSTERED (id)
    );
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.indexes
    WHERE object_id = OBJECT_ID('[OP].[tblQuestionReaction]')
      AND name = 'UQ_OP_tblQuestionReaction_Question_User'
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX UQ_OP_tblQuestionReaction_Question_User
        ON [OP].[tblQuestionReaction] (EventQuestionID, EventUserID);
END;

IF NOT EXISTS (
    SELECT 1
    FROM sys.indexes
    WHERE object_id = OBJECT_ID('[OP].[tblQuestionReaction]')
      AND name = 'IX_OP_tblQuestionReaction_Question_Glyph'
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_OP_tblQuestionReaction_Question_Glyph
        ON [OP].[tblQuestionReaction] (EventQuestionID, ActiveFlg)
        INCLUDE (Glyph);
END;

COMMIT;
GO
