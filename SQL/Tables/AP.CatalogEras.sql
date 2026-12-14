SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

IF OBJECT_ID(N'[AP].[CatalogEras]', N'U') IS NULL
BEGIN
    CREATE TABLE [AP].[CatalogEras] (
        [Code]      NVARCHAR(50) NOT NULL CONSTRAINT [PK_AP_CatalogEras] PRIMARY KEY,
        [LabelHu]   NVARCHAR(100) NOT NULL,
        [SortOrder] INT NOT NULL
    );
END
GO

DECLARE @e NVARCHAR(1) = NCHAR(233);

INSERT INTO [AP].[CatalogEras] ([Code], [LabelHu], [SortOrder])
SELECT v.[Code], v.[LabelHu], v.[SortOrder]
FROM (
    SELECT N'Retro' AS [Code], N'Retro' AS [LabelHu], 10 AS [SortOrder]
    UNION ALL SELECT N'Seventies',      N'70-es ' + @e + N'vek', 20
    UNION ALL SELECT N'Eighties',       N'80-as ' + @e + N'vek', 30
    UNION ALL SELECT N'Nineties',       N'90-es ' + @e + N'vek', 40
    UNION ALL SELECT N'TwoThousands',   N'2000-es ' + @e + N'vek', 50
    UNION ALL SELECT N'TwentyTens',     N'2010-es ' + @e + N'vek', 60
    UNION ALL SELECT N'TwentyTwenties', N'2020-as ' + @e + N'vek', 70
) AS v
WHERE NOT EXISTS (
    SELECT 1 FROM [AP].[CatalogEras] e WHERE e.[Code] = v.[Code]
);
GO