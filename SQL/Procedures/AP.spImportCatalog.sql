SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spImportCatalog]
    @UserID   BIGINT,
    @Mode     NVARCHAR(20) = N'skip',
    @RowsJson NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIMEOFFSET(0) = SYSDATETIMEOFFSET();
    SET @Mode = LOWER(LTRIM(RTRIM(ISNULL(@Mode, N'skip'))));
    IF @Mode = N'' SET @Mode = N'skip';

    IF @Mode NOT IN (N'upsert', N'skip')
    BEGIN
        SELECT CAST(-1 AS INT) AS ReturnValue,
               N'Érvénytelen Mode érték (upsert vagy skip engedélyezett).' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
        RETURN;
    END

    IF @RowsJson IS NULL OR LEFT(LTRIM(@RowsJson), 1) <> N'[' OR ISJSON(@RowsJson) <> 1
    BEGIN
        SELECT CAST(-1 AS INT) AS ReturnValue,
               N'A Rows tömb megadása kötelező.' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
        RETURN;
    END

    DECLARE @OwnTran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;

    BEGIN TRY
        IF @OwnTran = 1
            BEGIN TRANSACTION;

        DECLARE @ImportRows TABLE (
            RowIdx            INT NOT NULL PRIMARY KEY,
            RawArtist         NVARCHAR(400) NULL,
            RawTitle          NVARCHAR(400) NULL,
            RawHungarian      NVARCHAR(50) NULL,
            RawEra            NVARCHAR(100) NULL,
            RawGenre          NVARCHAR(100) NULL,
            RawPopularity     NVARCHAR(50) NULL,
            RawSourceFileName NVARCHAR(1000) NULL
        );

        INSERT INTO @ImportRows (RowIdx, RawArtist, RawTitle, RawHungarian, RawEra, RawGenre, RawPopularity, RawSourceFileName)
        SELECT
            TRY_CONVERT(INT, r.[key]),
            LTRIM(RTRIM(JSON_VALUE(r.[value], '$.Artist'))),
            LTRIM(RTRIM(JSON_VALUE(r.[value], '$.Title'))),
            LTRIM(RTRIM(JSON_VALUE(r.[value], '$.IsHungarian'))),
            LTRIM(RTRIM(COALESCE(JSON_VALUE(r.[value], '$.Era'), JSON_VALUE(r.[value], '$.EraCode')))),
            LTRIM(RTRIM(COALESCE(JSON_VALUE(r.[value], '$.Genre'), JSON_VALUE(r.[value], '$.GenreCode')))),
            COALESCE(
                NULLIF(LTRIM(RTRIM(JSON_VALUE(r.[value], '$.Popularity'))), N''),
                NULLIF(LTRIM(RTRIM(JSON_VALUE(r.[value], '$.PopularityScore'))), N'')
            ),
            COALESCE(
                NULLIF(LTRIM(RTRIM(JSON_VALUE(r.[value], '$.FileName'))), N''),
                NULLIF(LTRIM(RTRIM(JSON_VALUE(r.[value], '$.SourceFileName'))), N'')
            )
        FROM OPENJSON(@RowsJson) r
        WHERE TRY_CONVERT(INT, r.[key]) IS NOT NULL;

        DECLARE @ImportErrors TABLE (
            RowIndex INT NOT NULL,
            Artist   NVARCHAR(250) NULL,
            Title    NVARCHAR(250) NULL,
            Error    NVARCHAR(500) NOT NULL
        );

        DECLARE @ImportedCount INT = 0;
        DECLARE @SkippedCount  INT = 0;
        DECLARE @CurrRowIdx    INT = -1;

        DECLARE @RowArtist         NVARCHAR(400);
        DECLARE @RowTitle          NVARCHAR(400);
        DECLARE @RowHungRaw        NVARCHAR(50);
        DECLARE @RowEraRaw         NVARCHAR(100);
        DECLARE @RowGenreRaw       NVARCHAR(100);
        DECLARE @RowPopRaw         NVARCHAR(50);
        DECLARE @RowSourceFileName NVARCHAR(1000);
        DECLARE @RowIsHu           BIT;
        DECLARE @RowEraCode        NVARCHAR(50);
        DECLARE @RowGenreCode      NVARCHAR(50);
        DECLARE @RowPopularity     TINYINT;
        DECLARE @ParsedPop         INT;
        DECLARE @NormStr           NVARCHAR(100);
        DECLARE @ExistingCatId     BIGINT;

        WHILE 1 = 1
        BEGIN
            SELECT TOP 1
                @CurrRowIdx        = ir.RowIdx,
                @RowArtist         = NULLIF(ir.RawArtist, N''),
                @RowTitle          = NULLIF(ir.RawTitle, N''),
                @RowHungRaw        = NULLIF(ir.RawHungarian, N''),
                @RowEraRaw         = NULLIF(ir.RawEra, N''),
                @RowGenreRaw       = NULLIF(ir.RawGenre, N''),
                @RowPopRaw         = NULLIF(ir.RawPopularity, N''),
                @RowSourceFileName = NULLIF(ir.RawSourceFileName, N'')
            FROM @ImportRows ir
            WHERE ir.RowIdx > @CurrRowIdx
            ORDER BY ir.RowIdx ASC;

            IF @@ROWCOUNT = 0 BREAK;

            IF @RowArtist IS NULL OR @RowTitle IS NULL
            BEGIN
                INSERT INTO @ImportErrors (RowIndex, Artist, Title, Error)
                VALUES (@CurrRowIdx, LEFT(@RowArtist, 250), LEFT(@RowTitle, 250), N'Az Artist és Title mező kötelező.');
                CONTINUE;
            END

            IF LEN(@RowArtist) > 250 OR LEN(@RowTitle) > 250
            BEGIN
                INSERT INTO @ImportErrors (RowIndex, Artist, Title, Error)
                VALUES (@CurrRowIdx, LEFT(@RowArtist, 250), LEFT(@RowTitle, 250), N'Az Artist és Title legfeljebb 250 karakter lehet.');
                CONTINUE;
            END

            IF @RowSourceFileName IS NOT NULL AND LEN(@RowSourceFileName) > 260
            BEGIN
                INSERT INTO @ImportErrors (RowIndex, Artist, Title, Error)
                VALUES (@CurrRowIdx, LEFT(@RowArtist, 250), LEFT(@RowTitle, 250), N'A FileName / SourceFileName legfeljebb 260 karakter lehet.');
                CONTINUE;
            END

            -- Validate Popularity (0..100 integer or NULL)
            SET @RowPopularity = NULL;
            IF @RowPopRaw IS NOT NULL
            BEGIN
                SET @ParsedPop = TRY_CONVERT(INT, @RowPopRaw);
                IF @ParsedPop IS NULL OR @ParsedPop < 0 OR @ParsedPop > 100
                BEGIN
                    INSERT INTO @ImportErrors (RowIndex, Artist, Title, Error)
                    VALUES (@CurrRowIdx, LEFT(@RowArtist, 250), LEFT(@RowTitle, 250), N'Érvénytelen Popularity érték (0-100 egész szám engedélyezett): ' + @RowPopRaw);
                    CONTINUE;
                END
                SET @RowPopularity = CAST(@ParsedPop AS TINYINT);
            END

            -- Normalize IsHungarian (true/igen/magyar/1/HU)
            SET @RowIsHu = NULL;
            IF @RowHungRaw IS NULL
            BEGIN
                SET @RowIsHu = 0;
            END
            ELSE
            BEGIN
                SET @NormStr = LOWER(@RowHungRaw);
                IF @NormStr IN (N'true', N'1', N'igen', N'i', N'yes', N'y', N'magyar', N'hu', N'hun', N'hazai', N'x')
                    SET @RowIsHu = 1;
                ELSE IF @NormStr IN (N'false', N'0', N'nem', N'n', N'no', N'külföldi', N'kulfoldi', N'foreign', N'intl', N'en', N'international')
                    SET @RowIsHu = 0;
                ELSE
                BEGIN
                    INSERT INTO @ImportErrors (RowIndex, Artist, Title, Error)
                    VALUES (@CurrRowIdx, LEFT(@RowArtist, 250), LEFT(@RowTitle, 250), N'Érvénytelen IsHungarian érték: ' + @RowHungRaw);
                    CONTINUE;
                END
            END

            -- Normalize Era aliases -> AP.CatalogEras.Code
            SET @RowEraCode = NULL;
            IF @RowEraRaw IS NOT NULL
            BEGIN
                SET @NormStr = LOWER(@RowEraRaw);
                SET @RowEraCode = CASE
                    WHEN @NormStr IN (
                        N'retro', N'retró', N'oldies', N'classic', N'klasszikus',
                        N'50s', N'60s', N'50-es', N'60-as', N'50-es évek', N'60-as évek',
                        N'50-es evek', N'60-as evek', N'1950s', N'1960s', N'régi', N'regi'
                    ) THEN N'Retro'
                    WHEN @NormStr IN (
                        N'seventies', N'70s', N'70', N'70''s', N'1970s', N'1970',
                        N'70-es', N'70es', N'70-es évek', N'70-es evek',
                        N'hetvenes', N'hetvenes évek', N'hetvenes evek'
                    ) THEN N'Seventies'
                    WHEN @NormStr IN (
                        N'eighties', N'80s', N'80', N'80''s', N'1980s', N'1980',
                        N'80-as', N'80as', N'80-as évek', N'80-as evek',
                        N'nyolcvanas', N'nyolcvanas évek', N'nyolcvanas evek'
                    ) THEN N'Eighties'
                    WHEN @NormStr IN (
                        N'nineties', N'90s', N'90', N'90''s', N'1990s', N'1990',
                        N'90-es', N'90es', N'90-es évek', N'90-es evek',
                        N'kilencvenes', N'kilencvenes évek', N'kilencvenes evek'
                    ) THEN N'Nineties'
                    WHEN @NormStr IN (
                        N'twothousands', N'two_thousands', N'2000s', N'2000',
                        N'2000-es', N'2000es', N'2000-es évek', N'2000-es evek',
                        N'00s', N'00-s', N'00-as', N'00-ás',
                        N'kétezres', N'ketezres', N'kétezres évek', N'ketezres evek'
                    ) THEN N'TwoThousands'
                    WHEN @NormStr IN (
                        N'twentytens', N'twenty_tens', N'2010s', N'2010',
                        N'2010-es', N'2010es', N'2010-es évek', N'2010-es evek',
                        N'10s', N'10-es', N'10-es évek', N'10-es evek',
                        N'tízes', N'tizes', N'kétezertízes', N'ketezertizes'
                    ) THEN N'TwentyTens'
                    WHEN @NormStr IN (
                        N'twentytwenties', N'twenty_twenties', N'2020s', N'2020',
                        N'2020-as', N'2020as', N'2020-as évek', N'2020-as evek',
                        N'20s', N'20-as', N'20-as évek', N'20-as evek',
                        N'húszas', N'huszas', N'mai', N'új', N'uj', N'modern', N'aktuális', N'aktualis'
                    ) THEN N'TwentyTwenties'
                    ELSE NULL
                END;

                IF @RowEraCode IS NULL
                BEGIN
                    SELECT TOP 1 @RowEraCode = e.Code
                    FROM [AP].[CatalogEras] e
                    WHERE LOWER(e.Code) = @NormStr OR LOWER(e.LabelHu) = @NormStr;
                END

                IF @RowEraCode IS NULL
                BEGIN
                    INSERT INTO @ImportErrors (RowIndex, Artist, Title, Error)
                    VALUES (@CurrRowIdx, LEFT(@RowArtist, 250), LEFT(@RowTitle, 250), N'Ismeretlen korszak (Era): ' + @RowEraRaw);
                    CONTINUE;
                END
            END

            -- Normalize Genre aliases -> AP.CatalogGenres.Code
            SET @RowGenreCode = NULL;
            IF @RowGenreRaw IS NOT NULL
            BEGIN
                SET @NormStr = LOWER(@RowGenreRaw);
                SET @RowGenreCode = CASE
                    WHEN @NormStr IN (N'pop', N'synthpop', N'synth-pop', N'europop', N'sláger', N'slager', N'táncdal', N'tancdal') THEN N'Pop'
                    WHEN @NormStr IN (N'rock', N'classic rock', N'hard rock', N'pop rock', N'pop-rock', N'rock & roll', N'rock and roll', N'rock''n''roll', N'punk', N'punk rock') THEN N'Rock'
                    WHEN @NormStr IN (N'dance', N'disco', N'diszkó', N'diszko', N'eurodance', N'club', N'party', N'house', N'nu-disco', N'funk') THEN N'Dance'
                    WHEN @NormStr IN (N'hiphop', N'hip-hop', N'hip hop', N'rap', N'trap') THEN N'HipHop'
                    WHEN @NormStr IN (N'rnb', N'r&b', N'r & b', N'rhythm and blues', N'soul') THEN N'RnB'
                    WHEN @NormStr IN (N'metal', N'metál', N'heavy metal', N'nu metal', N'rock/metal') THEN N'Metal'
                    WHEN @NormStr IN (N'alternative', N'alternatív', N'alternativ', N'indie', N'indie rock', N'grunge', N'alter') THEN N'Alternative'
                    WHEN @NormStr IN (N'electronic', N'elektronikus', N'edm', N'techno', N'trance', N'electro', N'dnb', N'drum and bass', N'dubstep', N'synthwave') THEN N'Electronic'
                    WHEN @NormStr IN (N'latin', N'reggaeton', N'salsa', N'bachata', N'latin pop') THEN N'Latin'
                    WHEN @NormStr IN (N'folk', N'népzene', N'nepzene', N'mulatós', N'mulatos', N'folk / népzene', N'folk/népzene', N'népi', N'nepi', N'világzene', N'vilagzene', N'country') THEN N'Folk'
                    WHEN @NormStr IN (N'jazz', N'blues', N'swing', N'bossa nova') THEN N'Jazz'
                    WHEN @NormStr IN (N'other', N'egyéb', N'egyeb', N'vegyes', N'misc', N'soundtrack', N'filmzene', N'reggae', N'ska') THEN N'Other'
                    ELSE NULL
                END;

                IF @RowGenreCode IS NULL
                BEGIN
                    SELECT TOP 1 @RowGenreCode = g.Code
                    FROM [AP].[CatalogGenres] g
                    WHERE LOWER(g.Code) = @NormStr OR LOWER(g.LabelHu) = @NormStr;
                END

                IF @RowGenreCode IS NULL
                BEGIN
                    INSERT INTO @ImportErrors (RowIndex, Artist, Title, Error)
                    VALUES (@CurrRowIdx, LEFT(@RowArtist, 250), LEFT(@RowTitle, 250), N'Ismeretlen műfaj (Genre): ' + @RowGenreRaw);
                    CONTINUE;
                END
            END

            SET @ExistingCatId = NULL;
            SELECT TOP 1 @ExistingCatId = ct.Id
            FROM [AP].[CatalogTracks] ct WITH (UPDLOCK, HOLDLOCK)
            WHERE ct.ActiveFlg = 1
              AND ct.Artist = @RowArtist
              AND ct.Title = @RowTitle;

            IF @ExistingCatId IS NOT NULL
            BEGIN
                IF @Mode = N'upsert'
                BEGIN
                    UPDATE [AP].[CatalogTracks]
                    SET IsHungarian     = @RowIsHu,
                        EraCode         = @RowEraCode,
                        GenreCode       = @RowGenreCode,
                        PopularityScore = COALESCE(@RowPopularity, PopularityScore),
                        SourceFileName  = COALESCE(@RowSourceFileName, SourceFileName),
                        UpdatedAt       = @Now
                    WHERE Id = @ExistingCatId;
                    SET @ImportedCount = @ImportedCount + 1;
                END
                ELSE
                BEGIN
                    SET @SkippedCount = @SkippedCount + 1;
                END
            END
            ELSE
            BEGIN
                INSERT INTO [AP].[CatalogTracks] (
                    Artist, Title, IsHungarian, EraCode, GenreCode, PopularityScore, SourceFileName, ActiveFlg, CreatedAt, UpdatedAt
                )
                VALUES (
                    @RowArtist, @RowTitle, @RowIsHu, @RowEraCode, @RowGenreCode, @RowPopularity, @RowSourceFileName, 1, @Now, @Now
                );
                SET @ImportedCount = @ImportedCount + 1;
            END
        END

        DECLARE @ErrorsJson NVARCHAR(MAX) = ISNULL((
            SELECT RowIndex, Artist, Title, Error
            FROM @ImportErrors
            ORDER BY RowIndex ASC
            FOR JSON PATH, INCLUDE_NULL_VALUES
        ), N'[]');

        DECLARE @ResultJson NVARCHAR(MAX) = (
            SELECT
                @ImportedCount AS Imported,
                @SkippedCount AS Skipped,
                JSON_QUERY(@ErrorsJson) AS Errors
            FOR JSON PATH, WITHOUT_ARRAY_WRAPPER
        );

        IF @OwnTran = 1 AND @@TRANCOUNT > 0
            COMMIT TRANSACTION;

        SELECT CAST(1 AS INT) AS ReturnValue,
               N'Katalógus import befejezve.' AS ReturnDescription,
               @ResultJson AS ResultJson;
    END TRY
    BEGIN CATCH
        IF @OwnTran = 1 AND @@TRANCOUNT > 0
            ROLLBACK TRANSACTION;

        IF ERROR_NUMBER() IN (2601, 2627)
        BEGIN
            SELECT CAST(-1 AS INT) AS ReturnValue,
                   N'Ütköző vagy duplikált adat — próbáld újra!' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
            RETURN;
        END

        SELECT CAST(-1 AS INT) AS ReturnValue,
               ERROR_MESSAGE() AS ReturnDescription,
               CAST(NULL AS NVARCHAR(MAX)) AS ResultJson;
    END CATCH
END
GO
