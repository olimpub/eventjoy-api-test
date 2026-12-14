SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'AP')
    EXEC(N'CREATE SCHEMA [AP]');
GO

CREATE OR ALTER FUNCTION [AP].[fnNormalizeText]
(
    @Input NVARCHAR(500)
)
RETURNS NVARCHAR(500)
AS
BEGIN
    IF @Input IS NULL RETURN N'';

    DECLARE @s NVARCHAR(500) = LOWER(LTRIM(RTRIM(@Input)));
    IF @s = N'' RETURN N'';

    -- Remove apostrophes so "Don't" and "Dont" fold identically
    SET @s = REPLACE(@s, N'''', N'');
    SET @s = REPLACE(@s, N'’', N'');
    SET @s = REPLACE(@s, N'`', N'');

    -- Fold Hungarian & common Latin diacritics to ASCII
    SET @s = TRANSLATE(
        @s,
        N'áéíóöőúüűàâäãåèêëìîïòôõùûñçýÿžšđčćłńśźż',
        N'aeiooouuuaaaaaeeeiiiooouuncyyzsdcclnszz'
    );

    -- Replace any non [a-z0-9 ] character with space (binary collation for strict ASCII range)
    DECLARE @pos INT = PATINDEX(N'%[^a-z0-9 ]%', @s COLLATE Latin1_General_BIN2);
    WHILE @pos > 0
    BEGIN
        SET @s = STUFF(@s, @pos, 1, N' ');
        SET @pos = PATINDEX(N'%[^a-z0-9 ]%', @s COLLATE Latin1_General_BIN2);
    END

    -- Collapse repeated spaces
    WHILE CHARINDEX(N'  ', @s) > 0
        SET @s = REPLACE(@s, N'  ', N' ');

    RETURN LTRIM(RTRIM(@s));
END
GO

CREATE OR ALTER FUNCTION [AP].[fnNormalizeTrackKey]
(
    @Artist NVARCHAR(250),
    @Title  NVARCHAR(250)
)
RETURNS NVARCHAR(520)
AS
BEGIN
    DECLARE @na NVARCHAR(250) = [AP].[fnNormalizeText](@Artist);
    DECLARE @nt NVARCHAR(250) = [AP].[fnNormalizeText](@Title);

    IF @na <> N'' AND @nt <> N''
        RETURN @na + N'|' + @nt;

    IF @nt <> N''
        RETURN @nt;

    RETURN @na;
END
GO
