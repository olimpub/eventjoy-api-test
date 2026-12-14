SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

-- ============================================================================
-- OlimPub kabala maskot CDN integráció: ManifestKey oszlop + olvasó SP-k bővítése
-- Spec: FE_BE_INTEGRACIOS_SPECIFIKACIO.md §4.1–4.3, §7.5
--
-- Idempotens szkript: többször futtatható mellékhatás nélkül.
-- Megjegyzés a táblanévhez: az élő EventJoy.Api sémában a tábla neve [OP].[tblKabala]
-- (tervezeti doksikban OP.Kabala); a migráció mindkét táblanevet biztonságosan
-- ellenőrzi OBJECT_ID + COL_LENGTH alapján.
--
-- Seed: a repó nem tartalmazza a 25 kabala név -> manifest id leképezést, ezért
-- nem készül UPDATE seed; a ManifestKey értékeket (pl. '01_Zodrobi', '07_Panda')
-- sysadmin tölti ki.
-- ============================================================================

IF OBJECT_ID(N'[OP].[tblKabala]', N'U') IS NOT NULL
   AND COL_LENGTH(N'[OP].[tblKabala]', N'ManifestKey') IS NULL
BEGIN
    ALTER TABLE [OP].[tblKabala]
        ADD [ManifestKey] VARCHAR(64) NULL;
END
GO

IF OBJECT_ID(N'[OP].[Kabala]', N'U') IS NOT NULL
   AND COL_LENGTH(N'[OP].[Kabala]', N'ManifestKey') IS NULL
BEGIN
    ALTER TABLE [OP].[Kabala]
        ADD [ManifestKey] VARCHAR(64) NULL;
END
GO

-- 1. GET /api/op/master -> [OP].[spGetMasterData] bővítése k.ManifestKey oszloppal
CREATE OR ALTER PROCEDURE [OP].[spGetMasterData]
AS
BEGIN
    SET NOCOUNT ON;

    SELECT 'OpKabalas' AS DatasetName;
    SELECT
        k.id,
        k.Name,
        k.ActiveFlg,
        k.ManifestKey,
        (
            SELECT a.id, a.Slot, a.Kind, a.BlobUrl, a.Mime, a.SizeInBytes
            FROM [OP].[tblKabalaAsset] a
            WHERE a.KabalaID = k.id AND a.ActiveFlg = 1
            FOR JSON PATH
        ) AS AssetsJson
    FROM [OP].[tblKabala] k
    WHERE k.ActiveFlg = 1;

    SELECT 'OpTopics' AS DatasetName;
    SELECT id, Name, ActiveFlg FROM [OP].[tblTopic] WHERE ActiveFlg = 1;
END
GO

-- 2. GET /api/sysadmin/olimpub/kabalas -> [OP].[spAdminListKabala] bővítése k.ManifestKey oszloppal
--    (5. oszlopként, TeamCount után, így a meglévő 0..3 indexű olvasók nem törnek el)
CREATE OR ALTER PROCEDURE [OP].[spAdminListKabala]
AS
BEGIN
    SET NOCOUNT ON;

    IF OBJECT_ID(N'OP.tblTeam', N'U') IS NULL
    BEGIN
        SELECT
            k.id,
            k.Name,
            k.ActiveFlg,
            CAST(0 AS int) AS TeamCount,
            k.ManifestKey
        FROM OP.tblKabala AS k
        ORDER BY k.Name;
    END
    ELSE
    BEGIN
        SELECT
            k.id,
            k.Name,
            k.ActiveFlg,
            (
                SELECT COUNT(*)
                FROM OP.tblTeam AS t
                WHERE t.KabalaID = k.id
                  AND t.ActiveFlg = 1
            ) AS TeamCount,
            k.ManifestKey
        FROM OP.tblKabala AS k
        ORDER BY k.Name;
    END

    SELECT
        a.id,
        a.KabalaID,
        a.Slot,
        a.Kind,
        a.BlobUrl,
        a.Mime,
        a.SizeInBytes,
        a.ActiveFlg
    FROM OP.tblKabalaAsset AS a
    WHERE a.ActiveFlg = 1
    ORDER BY a.KabalaID, a.Slot;
END
GO
