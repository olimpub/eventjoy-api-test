SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO
-- =============================================
-- OlimPub (OP) ALL-TIME Question Statistics Seed
-- Migration: 010_Op_SeedAllTimeStats.sql
--
-- Deterministically seeds realistic ALL-TIME statistics (~30 quiz nights)
-- on [OP].[tblQuestion] for normal quiz questions only:
--   OP.tblQuestion q
--   JOIN OP.tblQuestionType qt ON q.QuestionTypeID = qt.id
--   WHERE LOWER(LTRIM(RTRIM(qt.Code))) <> N'no_options'
--
-- Does NOT touch OP.tblEventQuestion, OP.tblQuestionReactionLog, or extra questions.
-- Idempotent via [OP].[tblQuestionStatsSeedBackup] (if rowcount > 0, warns and returns).
-- Additive on existing real stats (old + simulated; Fastest updated only if faster or NULL).
-- Reverted by: 010_Op_SeedAllTimeStats_restore.sql
-- =============================================

SET NOCOUNT ON;
SET XACT_ABORT ON;

IF COL_LENGTH(N'[OP].[tblQuestion]', N'SubmittedTotal') IS NULL
BEGIN
    THROW 50100, N'Prerequisite missing: run 009_Op_QuestionStats.sql before 010_Op_SeedAllTimeStats.sql.', 1;
END;

BEGIN TRY
    BEGIN TRAN;

    -- =============================================
    -- 1. Ensure backup table exists & check idempotency
    -- =============================================
    IF OBJECT_ID(N'[OP].[tblQuestionStatsSeedBackup]', N'U') IS NULL
    BEGIN
        CREATE TABLE [OP].[tblQuestionStatsSeedBackup] (
            QuestionID        INT            NOT NULL,
            SubmittedTotal    INT            NOT NULL,
            CorrectTotal      INT            NOT NULL,
            ReactHeart        INT            NOT NULL,
            ReactLaugh        INT            NOT NULL,
            ReactFire         INT            NOT NULL,
            ReactSad          INT            NOT NULL,
            ReactPoop         INT            NOT NULL,
            FastestElapsedSec DECIMAL(8,3)   NULL,
            FastestNickname   NVARCHAR(200)  NULL,
            FastestTeamName   NVARCHAR(200)  NULL,
            BackedUpAtUtc     DATETIMEOFFSET NOT NULL
                CONSTRAINT DF_OP_tblQuestionStatsSeedBackup_BackedUpAtUtc DEFAULT (SYSDATETIMEOFFSET()),
            CONSTRAINT PK_OP_tblQuestionStatsSeedBackup PRIMARY KEY CLUSTERED (QuestionID)
        );
    END;

    DECLARE @ExistingBackupRows INT = (
        SELECT COUNT(*) FROM [OP].[tblQuestionStatsSeedBackup]
    );

    IF @ExistingBackupRows > 0
    BEGIN
        COMMIT TRAN;
        PRINT N'WARNING: [OP].[tblQuestionStatsSeedBackup] already contains '
            + CAST(@ExistingBackupRows AS NVARCHAR(20))
            + N' row(s). All-time stats seed already applied; skipping (idempotent).';
        RETURN;
    END;

    -- =============================================
    -- 2. Simulation parameters (~30 quiz nights)
    -- =============================================
    DECLARE @QuizPlays       INT = 30;
    DECLARE @QPerQuiz        INT = 55;
    DECLARE @AvgParticipants INT = 47;
    DECLARE @BankSize        INT = (
        SELECT COUNT(*)
        FROM [OP].[tblQuestion] q
        INNER JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
        WHERE LOWER(LTRIM(RTRIM(qt.Code))) <> N'no_options'
    );

    IF @BankSize = 0
    BEGIN
        COMMIT TRAN;
        PRINT N'WARNING: No normal quiz questions found (qt.Code <> ''no_options''). Nothing to seed.';
        RETURN;
    END;

    DECLARE @BaseAppearances FLOAT = CAST(@QuizPlays * @QPerQuiz AS FLOAT) / CAST(@BankSize AS FLOAT);

    -- =============================================
    -- 3. Backup existing stats for all normal questions
    -- =============================================
    INSERT INTO [OP].[tblQuestionStatsSeedBackup] (
        QuestionID,
        SubmittedTotal,
        CorrectTotal,
        ReactHeart,
        ReactLaugh,
        ReactFire,
        ReactSad,
        ReactPoop,
        FastestElapsedSec,
        FastestNickname,
        FastestTeamName,
        BackedUpAtUtc
    )
    SELECT
        q.id,
        ISNULL(q.SubmittedTotal, 0),
        ISNULL(q.CorrectTotal, 0),
        ISNULL(q.ReactHeart, 0),
        ISNULL(q.ReactLaugh, 0),
        ISNULL(q.ReactFire, 0),
        ISNULL(q.ReactSad, 0),
        ISNULL(q.ReactPoop, 0),
        q.FastestElapsedSec,
        q.FastestNickname,
        q.FastestTeamName,
        SYSDATETIMEOFFSET()
    FROM [OP].[tblQuestion] q
    INNER JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
    WHERE LOWER(LTRIM(RTRIM(qt.Code))) <> N'no_options'
      AND NOT EXISTS (
          SELECT 1
          FROM [OP].[tblQuestionStatsSeedBackup] b
          WHERE b.QuestionID = q.id
      );

    DECLARE @BackedUpCount INT = @@ROWCOUNT;

    -- =============================================
    -- 4. Hungarian pub-quiz FastestNickname + FastestTeamName roster (72 entries)
    --    Uses NCHAR() for Hungarian diacritics (mojibake-safe across sqlcmd codepages)
    -- =============================================
    DECLARE @a  NVARCHAR(1) = NCHAR(225); -- a acute
    DECLARE @e  NVARCHAR(1) = NCHAR(233); -- e acute
    DECLARE @i  NVARCHAR(1) = NCHAR(237); -- i acute
    DECLARE @o  NVARCHAR(1) = NCHAR(243); -- o acute
    DECLARE @oe NVARCHAR(1) = NCHAR(246); -- o umlaut
    DECLARE @od NVARCHAR(1) = NCHAR(337); -- o double acute
    DECLARE @u  NVARCHAR(1) = NCHAR(250); -- u acute
    DECLARE @ue NVARCHAR(1) = NCHAR(252); -- u umlaut
    DECLARE @E_ NVARCHAR(1) = NCHAR(201); -- E acute

    DECLARE @FastestRoster TABLE (
        Idx      INT           NOT NULL PRIMARY KEY,
        Nickname NVARCHAR(200) NOT NULL,
        TeamName NVARCHAR(200) NOT NULL
    );

    INSERT INTO @FastestRoster (Idx, Nickname, TeamName)
    VALUES
        ( 1, N'Kocka88',                                 N'A Kv' + @i + N'zkir' + @a + N'lyok'),
        ( 2, N'BorozoBence',                             N'Fr' + @oe + N'ccs Kommand' + @o),
        ( 3, N'Zsofi94',                                 N'S' + @oe + N'r' + @oe + N'k ' + @e + N's ' + @E_ + N'sz'),
        ( 4, N'Laci_BP',                                 N'B' + @oe + N'lcs Baglyok'),
        ( 5, N'TomiVill' + @a + N'm',                    N'K' + @e + N'k Oroszl' + @a + N'n'),
        ( 6, N'NoriKviz',                                N'Piros R' + @o + N'k' + @a + N'k'),
        ( 7, N'Gergo_HU',                                N'Agytorna Brig' + @a + N'd'),
        ( 8, N'PetiTurbo',                               N'Arany Kors' + @o),
        ( 9, N'Kata99',                                  N'Kocsmai Professzorok'),
        (10, N'MateFlash',                               N'Pesti P' + @a + N'rducok'),
        (11, N'Dori_X',                                  N'Tud' + @a + N's Szomja'),
        (12, N'Bala77',                                  N'Kisfr' + @oe + N'ccs Club'),
        (13, N'EsztiPro',                                N'Szuper Agyak'),
        (14, N'DaniAce',                                 N'Vill' + @a + N'mv' + @a + N'lasz'),
        (15, N'Marci_91',                                N'Csapolt Zsenik'),
        (16, N'AnnaSpark',                               N'Budai Bagolyf' + @e + N'szek'),
        (17, N'FeriMester',                              N'M' + @e + N'g Egy K' + @oe + N'r'),
        (18, N'VikiZoom',                                N'Tipp-Topp Csapat'),
        (19, N'Csabi_07',                                N'H' + @a + N'ts' + @o + N' Asztal'),
        (20, N'LiliKocka',                               N'K' + @oe + N'd' + @oe + N's Fejek'),
        (21, N'BalazsIQ',                                N'Duna Partiz' + @a + N'nok'),
        (22, N'Rebi_BP',                                 N'Sz' + @oe + N'rnyen Okosak'),
        (23, N'Attila84',                                N'P' + @a + N'linka Expressz'),
        (24, N'SaciStar',                                N'V' + @a + N'rosi Legend' + @a + N'k'),
        (25, N'TiborMax',                                N'K' + @a + N'v' + @e + N'zacc Zsenik'),
        (26, N'BogiBee',                                 N'Nyer' + @od + N' Sz' + @e + N'ria'),
        (27, N'Roli_95',                                 N'K' + @e + N't L' + @e + N'p' + @e + N's El' + @od + N'ny'),
        (28, N'Fanni_Q',                                 N'Gondolatolvas' + @o + N'k'),
        (29, N'ZoliQuick',                               N'Kors' + @o + N'nyi Tud' + @a + N's'),
        (30, N'Hanna_22',                                N'Pult Melletti Maffia'),
        (31, N'Kriszti' + @a + N'n89',                   N'T' + @oe + N'bb Mint Szerencse'),
        (32, N'OrsiFox',                                 N'R' + @o + N'kav' + @a + N'r'),
        (33, N'Miki_Pub',                                N'F' + @e + N'nysebess' + @e + N'g'),
        (34, N'Eniko_87',                                N'K' + @e + N'rd' + @od + N'jelek'),
        (35, N'JaniRocket',                              N'B' + @a + N'tors' + @a + N'g Pr' + @o + N'ba'),
        (36, N'Betti_93',                                N'Sz' + @u + N'r' + @o + N's Kaktuszok'),
        (37, N'Andris_K',                                N'Magyar V' + @a + N'ndorok'),
        (38, N'KingaNova',                               N'Csillag' + @a + N'szok'),
        (39, N'Norbi82',                                 N'Habos Babos'),
        (40, N'Luca_Quiz',                               N'K' + @oe + N'nyvmolyok'),
        (41, N'Gabi_79',                                 N'Utols' + @o + N' Pillanat'),
        (42, N'Timcsy',                                  N'T' + @ue + N'zek ' + @e + N's Vizek'),
        (43, N'Pali_Pro',                                N'Mesterl' + @oe + N'v' + @e + N'szek'),
        (44, N'Dorka_S',                                 N'K' + @e + N'k B' + @a + N'ln' + @a + N'k'),
        (45, N'Barni90',                                 N'V' + @e + N'g' + @o + N'ra Csapat'),
        (46, N'KittiDash',                               N'P' + @e + N'ntek Esti Csoda'),
        (47, N'Soma_IQ',                                 N'Logika Lovagjai'),
        (48, N'Dia_96',                                  N'V' + @oe + N'r' + @oe + N's S' + @a + N'rk' + @a + N'nyok'),
        (49, N'Viktor_X',                                N'Agytr' + @oe + N'szt 2000'),
        (50, N'Melinda7',                                N'Titkos Fegyver'),
        (51, N'Karesz86',                                N'S' + @oe + N'rcsap Alakulat'),
        (52, N'Greta_HU',                                N'M' + @a + N'sodik Hull' + @a + N'm'),
        (53, N'Levente92',                               N'Fekete Lovagok'),
        (54, N'Szilvi_Q',                                N'Gyors' + @i + N't' + @o + N's' + @a + N'v'),
        (55, N'AdamBolt',                                N'Bajnokok Asztala'),
        (56, N'Niki_01',                                 N'Z' + @oe + N'ld L' + @a + N'mp' + @a + N'sok'),
        (57, N'Ricsi85',                                 N'K' + @oe + N'zp' + @a + N'lya Kir' + @a + N'lyai'),
        (58, N'Petra_M',                                 N'T' + @a + N'volugr' + @o + N'k'),
        (59, N'Oliver_98',                               N'H' + @o + N'd' + @i + N't' + @o + N'k'),
        (60, N'Csilla_K',                                N'Aranycsapat Jr.'),
        (61, N'MisiTurbo',                               N'V' + @i + N'z' + @a + N'll' + @o + N' Agyak'),
        (62, N'Evi_88',                                  N'Sz' + @a + N'rnyal' + @o + N' Sasok'),
        (63, N'Boti_97',                                 N'P' + @a + N'rduc K' + @oe + N'lyk' + @oe + N'k'),
        (64, N'ZitaQuiz',                                N'F' + @od + N'nix Madarak'),
        (65, N'Gyuri_76',                                N'Nagyfr' + @oe + N'ccs Mesterek'),
        (66, N'Blanka_V',                                N'Hajnali Baglyok'),
        (67, N'Imi_Fast',                                N'Sz' + @e + N'lsebesek'),
        (68, N'Reka_90',                                 N'M' + @a + N'gneses Elme'),
        (69, N'Tamas_BP',                                N'Budapest Blitz'),
        (70, N'Judit_83',                                N'T' + @oe + N'k' + @e + N'letes V' + @a + N'lasz'),
        (71, N'Kornel94',                                N'K' + @a + N'osz Brig' + @a + N'd'),
        (72, N'Fruzsi_K',                                N'Cs' + @u + N'csform' + @a + N'ban');

    DECLARE @RosterCount INT = (SELECT COUNT(*) FROM @FastestRoster);

    -- =============================================
    -- 5. Compute deterministic per-question simulated stats
    -- =============================================
    ;WITH BaseQuestions AS (
        SELECT
            q.id AS QuestionID,
            LOWER(LTRIM(RTRIM(qt.Code))) AS TypeCode,
            CASE WHEN ISNULL(q.TimeSec, 0) <= 0 THEN 20 ELSE q.TimeSec END AS EffectiveTimeSec,
            -- Independent deterministic uniform [0, 1) variates derived from CHECKSUM + QuestionID
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|app1|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uApp1,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|app2|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uApp2,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|app3|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uApp3,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|resp|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uResp,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|corr1|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uCorr1,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|corr2|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uCorr2,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|rrate|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uReactRate,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|rheart|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uHeart,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|rlaugh|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uLaugh,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|rfire|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uFire,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|rsad|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uSad,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|rpoop|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uPoop,
            CAST(ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|fast|', q.id))) AS BIGINT)) % 100000 AS FLOAT) / 100000.0 AS uFast,
            CAST((ABS(CAST(CHECKSUM(HASHBYTES('SHA2_256', CONCAT(N'op_seed_v1|who|', q.id))) AS BIGINT)) % @RosterCount) + 1 AS INT) AS RosterIdx
        FROM [OP].[tblQuestion] q
        INNER JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
        WHERE LOWER(LTRIM(RTRIM(qt.Code))) <> N'no_options'
    ),
    Step1_Counts AS (
        SELECT
            b.*,
            -- Poisson-like bell-shaped appearances around @BaseAppearances (+-30%), minimum 1
            CASE
                WHEN CAST(ROUND(@BaseAppearances * (1.0 + 0.30 * (((b.uApp1 + b.uApp2 + b.uApp3) / 3.0) * 2.0 - 1.0)), 0) AS INT) < 1
                THEN 1
                ELSE CAST(ROUND(@BaseAppearances * (1.0 + 0.30 * (((b.uApp1 + b.uApp2 + b.uApp3) / 3.0) * 2.0 - 1.0)), 0) AS INT)
            END AS Appearances,
            -- Hash-based response rate in [0.85, 0.95]
            0.85 + 0.10 * b.uResp AS ResponseRate,
            -- Type-aware correct rate strictly within [0.20, 0.90], weighted average ~60%
            CASE
                WHEN b.TypeCode IN (N'true_false', N'boolean', N'tf') THEN 0.64 + 0.26 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
                WHEN b.TypeCode = N'single'                           THEN 0.40 + 0.50 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
                WHEN b.TypeCode = N'multi'                            THEN 0.35 + 0.40 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
                WHEN b.TypeCode = N'category'                         THEN 0.28 + 0.40 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
                WHEN b.TypeCode = N'match'                            THEN 0.26 + 0.40 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
                WHEN b.TypeCode = N'order'                            THEN 0.24 + 0.40 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
                WHEN b.TypeCode = N'freetext'                         THEN 0.20 + 0.40 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
                ELSE                                                       0.35 + 0.40 * (0.70 * b.uCorr1 + 0.30 * b.uCorr2)
            END AS RawCorrectRate
        FROM BaseQuestions b
    ),
    Step2_Totals AS (
        SELECT
            s1.*,
            CASE
                WHEN s1.RawCorrectRate < 0.20 THEN 0.20
                WHEN s1.RawCorrectRate > 0.90 THEN 0.90
                ELSE s1.RawCorrectRate
            END AS CorrectRate,
            CASE
                WHEN CAST(ROUND(CAST(s1.Appearances AS FLOAT) * CAST(@AvgParticipants AS FLOAT) * s1.ResponseRate, 0) AS INT) < 1
                THEN 1
                ELSE CAST(ROUND(CAST(s1.Appearances AS FLOAT) * CAST(@AvgParticipants AS FLOAT) * s1.ResponseRate, 0) AS INT)
            END AS SimSubmittedTotal
        FROM Step1_Counts s1
    ),
    Step3_Details AS (
        SELECT
            s2.QuestionID,
            s2.SimSubmittedTotal,
            CASE
                WHEN CAST(ROUND(CAST(s2.SimSubmittedTotal AS FLOAT) * s2.CorrectRate, 0) AS INT) > s2.SimSubmittedTotal THEN s2.SimSubmittedTotal
                WHEN CAST(ROUND(CAST(s2.SimSubmittedTotal AS FLOAT) * s2.CorrectRate, 0) AS INT) < 0 THEN 0
                ELSE CAST(ROUND(CAST(s2.SimSubmittedTotal AS FLOAT) * s2.CorrectRate, 0) AS INT)
            END AS SimCorrectTotal,
            -- Total reactions: 5%..25% of respondents
            CAST(ROUND(CAST(s2.SimSubmittedTotal AS FLOAT) * (0.05 + 0.20 * s2.uReactRate), 0) AS INT) AS SimReactTotal,
            -- Reaction weights: Heart/Laugh/Fire common, Sad higher when CorrectRate is low, Poop rare
            (0.25 + 0.14 * s2.uHeart) AS wHeart,
            (0.21 + 0.16 * s2.uLaugh) AS wLaugh,
            (0.24 + 0.16 * s2.uFire + CASE WHEN s2.CorrectRate >= 0.70 THEN 0.08 ELSE 0.00 END) AS wFire,
            (CASE
                WHEN s2.CorrectRate < 0.40 THEN 0.25 + 0.15 * s2.uSad
                WHEN s2.CorrectRate < 0.55 THEN 0.10 + 0.08 * s2.uSad
                ELSE                            0.03 + 0.05 * s2.uSad
             END) AS wSad,
            (0.015 + 0.030 * s2.uPoop + CASE WHEN s2.CorrectRate < 0.35 THEN 0.025 ELSE 0.000 END) AS wPoop,
            -- FastestElapsedSec: 0.9-4.5s when TimeSec<=30 (true_false faster), scaled when TimeSec>30, capped at EffectiveTimeSec
            CASE
                WHEN s2.TypeCode IN (N'true_false', N'boolean', N'tf') THEN (0.70 + 1.50 * s2.uFast)
                WHEN s2.TypeCode = N'single'                           THEN (0.90 + 2.70 * s2.uFast)
                WHEN s2.TypeCode = N'multi'                            THEN (1.60 + 2.60 * s2.uFast)
                WHEN s2.TypeCode = N'freetext'                         THEN (1.80 + 2.70 * s2.uFast)
                WHEN s2.TypeCode IN (N'order', N'match', N'category')  THEN (2.10 + 2.40 * s2.uFast)
                ELSE                                                        (1.10 + 3.10 * s2.uFast)
            END * CASE
                WHEN s2.EffectiveTimeSec <= 30 THEN 1.0
                ELSE CAST(s2.EffectiveTimeSec AS FLOAT) / 30.0
            END AS RawFastestSec,
            s2.EffectiveTimeSec,
            s2.RosterIdx
        FROM Step2_Totals s2
    ),
    Step4_Reactions AS (
        SELECT
            s3.QuestionID,
            s3.SimSubmittedTotal,
            s3.SimCorrectTotal,
            s3.SimReactTotal,
            CAST(FLOOR(CAST(s3.SimReactTotal AS FLOAT) * (s3.wHeart / (s3.wHeart + s3.wLaugh + s3.wFire + s3.wSad + s3.wPoop))) AS INT) AS SimReactHeart,
            CAST(FLOOR(CAST(s3.SimReactTotal AS FLOAT) * (s3.wLaugh / (s3.wHeart + s3.wLaugh + s3.wFire + s3.wSad + s3.wPoop))) AS INT) AS SimReactLaugh,
            CAST(FLOOR(CAST(s3.SimReactTotal AS FLOAT) * (s3.wSad   / (s3.wHeart + s3.wLaugh + s3.wFire + s3.wSad + s3.wPoop))) AS INT) AS SimReactSad,
            CAST(FLOOR(CAST(s3.SimReactTotal AS FLOAT) * (s3.wPoop  / (s3.wHeart + s3.wLaugh + s3.wFire + s3.wSad + s3.wPoop))) AS INT) AS SimReactPoop,
            CASE
                WHEN s3.SimCorrectTotal <= 0 THEN CAST(NULL AS DECIMAL(8,3))
                ELSE CAST(ROUND(
                    CASE
                        WHEN s3.RawFastestSec > CAST(s3.EffectiveTimeSec AS FLOAT) THEN CAST(s3.EffectiveTimeSec AS FLOAT)
                        WHEN s3.RawFastestSec < 0.500 THEN 0.500
                        ELSE s3.RawFastestSec
                    END, 3) AS DECIMAL(8,3))
            END AS SimFastestElapsedSec,
            s3.RosterIdx
        FROM Step3_Details s3
    ),
    Simulated AS (
        SELECT
            s4.QuestionID,
            s4.SimSubmittedTotal,
            s4.SimCorrectTotal,
            s4.SimReactHeart,
            s4.SimReactLaugh,
            (s4.SimReactTotal - (s4.SimReactHeart + s4.SimReactLaugh + s4.SimReactSad + s4.SimReactPoop)) AS SimReactFire,
            s4.SimReactSad,
            s4.SimReactPoop,
            s4.SimFastestElapsedSec,
            CASE WHEN s4.SimFastestElapsedSec IS NOT NULL THEN r.Nickname ELSE NULL END AS SimFastestNickname,
            CASE WHEN s4.SimFastestElapsedSec IS NOT NULL THEN r.TeamName ELSE NULL END AS SimFastestTeamName
        FROM Step4_Reactions s4
        INNER JOIN @FastestRoster r ON r.Idx = s4.RosterIdx
    )
    UPDATE q
    SET
        -- Additive merge: preserves existing real data when SubmittedTotal > 0 (old + simulated)
        q.SubmittedTotal = ISNULL(q.SubmittedTotal, 0) + sim.SimSubmittedTotal,
        q.CorrectTotal   = ISNULL(q.CorrectTotal,   0) + sim.SimCorrectTotal,
        q.ReactHeart     = ISNULL(q.ReactHeart,     0) + sim.SimReactHeart,
        q.ReactLaugh     = ISNULL(q.ReactLaugh,     0) + sim.SimReactLaugh,
        q.ReactFire      = ISNULL(q.ReactFire,      0) + sim.SimReactFire,
        q.ReactSad       = ISNULL(q.ReactSad,       0) + sim.SimReactSad,
        q.ReactPoop      = ISNULL(q.ReactPoop,      0) + sim.SimReactPoop,
        -- Fastest updated only when simulated is strictly faster or existing is NULL
        q.FastestElapsedSec = CASE
            WHEN sim.SimFastestElapsedSec IS NOT NULL
             AND (q.FastestElapsedSec IS NULL OR sim.SimFastestElapsedSec < q.FastestElapsedSec)
            THEN sim.SimFastestElapsedSec
            ELSE q.FastestElapsedSec
        END,
        q.FastestNickname = CASE
            WHEN sim.SimFastestElapsedSec IS NOT NULL
             AND (q.FastestElapsedSec IS NULL OR sim.SimFastestElapsedSec < q.FastestElapsedSec)
            THEN sim.SimFastestNickname
            ELSE q.FastestNickname
        END,
        q.FastestTeamName = CASE
            WHEN sim.SimFastestElapsedSec IS NOT NULL
             AND (q.FastestElapsedSec IS NULL OR sim.SimFastestElapsedSec < q.FastestElapsedSec)
            THEN sim.SimFastestTeamName
            ELSE q.FastestTeamName
        END
    FROM [OP].[tblQuestion] q
    INNER JOIN Simulated sim ON sim.QuestionID = q.id;

    DECLARE @UpdatedCount INT = @@ROWCOUNT;

    COMMIT TRAN;

    PRINT N'OK: Backed up ' + CAST(@BackedUpCount AS NVARCHAR(20))
        + N' and seeded ' + CAST(@UpdatedCount AS NVARCHAR(20))
        + N' normal quiz question(s) in [OP].[tblQuestion] (BankSize='
        + CAST(@BankSize AS NVARCHAR(20)) + N', QuizPlays='
        + CAST(@QuizPlays AS NVARCHAR(20)) + N', QPerQuiz='
        + CAST(@QPerQuiz AS NVARCHAR(20)) + N', AvgParticipants='
        + CAST(@AvgParticipants AS NVARCHAR(20)) + N').';
END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
        ROLLBACK TRAN;
    THROW;
END CATCH;
GO
