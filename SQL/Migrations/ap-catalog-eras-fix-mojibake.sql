/* Idempotent fix: AP.CatalogEras / AP.CatalogGenres LabelHu mojibake (UTF-8 double-decode).
   Safe to re-run; updates only when LabelHu differs from target. */
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

DECLARE @e NVARCHAR(1) = NCHAR(233); /* é */
DECLARE @a NVARCHAR(1) = NCHAR(225); /* á */
DECLARE @i NVARCHAR(1) = NCHAR(237); /* í */

UPDATE e
SET LabelHu = v.LabelHu
FROM [AP].[CatalogEras] e
INNER JOIN (VALUES
    (N'Seventies',      N'70-es '  + @e + N'vek'),
    (N'Eighties',       N'80-as '  + @e + N'vek'),
    (N'Nineties',       N'90-es '  + @e + N'vek'),
    (N'TwoThousands',   N'2000-es ' + @e + N'vek'),
    (N'TwentyTens',     N'2010-es ' + @e + N'vek'),
    (N'TwentyTwenties', N'2020-as ' + @e + N'vek')
) AS v(Code, LabelHu) ON v.Code = e.Code
WHERE e.LabelHu <> v.LabelHu;

UPDATE g
SET LabelHu = v.LabelHu
FROM [AP].[CatalogGenres] g
INNER JOIN (VALUES
    (N'Metal',        N'Met' + @a + N'l'),
    (N'Alternative',  N'Alternat' + @i + N'v'),
    (N'Folk',         N'Folk / N' + @e + N'pzene'),
    (N'Other',        N'Egy' + @e + N'b')
) AS v(Code, LabelHu) ON v.Code = g.Code
WHERE g.LabelHu <> v.LabelHu;
GO