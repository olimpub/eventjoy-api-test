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

INSERT INTO [AP].[CatalogEras] ([Code], [LabelHu], [SortOrder])
SELECT v.[Code], v.[LabelHu], v.[SortOrder]
FROM (VALUES
    (N'Retro',          N'Retro',        10),
    (N'Seventies',      N'70-es évek',   20),
    (N'Eighties',       N'80-as évek',   30),
    (N'Nineties',       N'90-es évek',   40),
    (N'TwoThousands',   N'2000-es évek', 50),
    (N'TwentyTens',     N'2010-es évek', 60),
    (N'TwentyTwenties', N'2020-as évek', 70)
) AS v([Code], [LabelHu], [SortOrder])
WHERE NOT EXISTS (
    SELECT 1 FROM [AP].[CatalogEras] e WHERE e.[Code] = v.[Code]
);
GO
