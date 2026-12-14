SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[CatalogGenres]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[CatalogGenres] (
        [Code]      NVARCHAR(50) NOT NULL CONSTRAINT [PK_AP_CatalogGenres] PRIMARY KEY,
        [LabelHu]   NVARCHAR(100) NOT NULL,
        [SortOrder] INT NOT NULL
    );
END
GO

DECLARE @e NVARCHAR(1) = NCHAR(233);
DECLARE @a NVARCHAR(1) = NCHAR(225);
DECLARE @i NVARCHAR(1) = NCHAR(237);

INSERT INTO [AP].[CatalogGenres] ([Code], [LabelHu], [SortOrder])
SELECT v.[Code], v.[LabelHu], v.[SortOrder]
FROM (
    SELECT N'Pop' AS [Code], N'Pop' AS [LabelHu], 10 AS [SortOrder]
    UNION ALL SELECT N'Rock',        N'Rock', 20
    UNION ALL SELECT N'Dance',       N'Dance', 30
    UNION ALL SELECT N'HipHop',      N'Hip-Hop', 40
    UNION ALL SELECT N'RnB',         N'R&B', 50
    UNION ALL SELECT N'Metal',       N'Met' + @a + N'l', 60
    UNION ALL SELECT N'Alternative', N'Alternat' + @i + N'v', 70
    UNION ALL SELECT N'Electronic',  N'Elektronikus', 80
    UNION ALL SELECT N'Latin',       N'Latin', 90
    UNION ALL SELECT N'Folk',        N'Folk / N' + @e + N'pzene', 100
    UNION ALL SELECT N'Jazz',        N'Jazz', 110
    UNION ALL SELECT N'Other',       N'Egy' + @e + N'b', 120
) AS v
WHERE NOT EXISTS (
    SELECT 1 FROM [AP].[CatalogGenres] g WHERE g.[Code] = v.[Code]
);
GO