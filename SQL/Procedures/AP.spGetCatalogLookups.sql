SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spGetCatalogLookups]
AS
BEGIN
    SET NOCOUNT ON;

    -- RS1: Eras
    SELECT Code, LabelHu, SortOrder
    FROM [AP].[CatalogEras]
    ORDER BY SortOrder ASC, Code ASC;

    -- RS2: Genres
    SELECT Code, LabelHu, SortOrder
    FROM [AP].[CatalogGenres]
    ORDER BY SortOrder ASC, Code ASC;
END
GO
