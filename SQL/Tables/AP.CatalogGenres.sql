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

INSERT INTO [AP].[CatalogGenres] ([Code], [LabelHu], [SortOrder])
SELECT v.[Code], v.[LabelHu], v.[SortOrder]
FROM (VALUES
    (N'Pop',         N'Pop',            10),
    (N'Rock',        N'Rock',           20),
    (N'Dance',       N'Dance',          30),
    (N'HipHop',      N'Hip-Hop',        40),
    (N'RnB',         N'R&B',            50),
    (N'Metal',       N'Metál',          60),
    (N'Alternative', N'Alternatív',     70),
    (N'Electronic',  N'Elektronikus',   80),
    (N'Latin',       N'Latin',          90),
    (N'Folk',        N'Folk / Népzene', 100),
    (N'Jazz',        N'Jazz',           110),
    (N'Other',       N'Egyéb',          120)
) AS v([Code], [LabelHu], [SortOrder])
WHERE NOT EXISTS (
    SELECT 1 FROM [AP].[CatalogGenres] g WHERE g.[Code] = v.[Code]
);
GO
