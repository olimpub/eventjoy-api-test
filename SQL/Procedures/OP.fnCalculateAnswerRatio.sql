SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
GO

CREATE OR ALTER FUNCTION [OP].[fnCalculateAnswerRatio](@AnswerID INT)
RETURNS DECIMAL(5,4)
AS
BEGIN
    DECLARE @Ratio DECIMAL(5,4) = 0.0000;
    
    DECLARE @QuestionID INT;
    DECLARE @TypeCode NVARCHAR(16);

    SELECT 
        @QuestionID = q.id,
        @TypeCode = LOWER(LTRIM(RTRIM(qt.Code)))
    FROM [OP].[tblAnswer] a
    JOIN [OP].[tblEventQuestion] eq ON a.EventQuestionID = eq.id
    JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
    JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
    WHERE a.id = @AnswerID;

    IF @QuestionID IS NULL RETURN 0.0000;

    IF @TypeCode = 'single'
    BEGIN
        DECLARE @PickedCount INT = (
            SELECT COUNT(DISTINCT ai.OptionID)
            FROM [OP].[tblAnswerItem] ai
            WHERE ai.AnswerID = @AnswerID AND ai.OptionID IS NOT NULL
        );

        IF @PickedCount = 1 AND EXISTS (
            SELECT 1
            FROM [OP].[tblAnswerItem] ai
            JOIN [OP].[tblQuestionCorrectAnswer] ca ON ai.OptionID = ca.OptionID AND ca.QuestionID = @QuestionID
            WHERE ai.AnswerID = @AnswerID AND ai.OptionID IS NOT NULL
        )
        BEGIN
            SET @Ratio = 1.0000;
        END
    END
    ELSE IF @TypeCode = 'multi'
    BEGIN
        DECLARE @TotalCorrect INT = (
            SELECT COUNT(DISTINCT OptionID)
            FROM [OP].[tblQuestionCorrectAnswer]
            WHERE QuestionID = @QuestionID AND OptionID IS NOT NULL
        );
        IF @TotalCorrect = 0 RETURN 0.0000;

        DECLARE @SelectedCorrect INT = (
            SELECT COUNT(DISTINCT ai.OptionID)
            FROM [OP].[tblAnswerItem] ai
            JOIN [OP].[tblQuestionCorrectAnswer] ca ON ai.OptionID = ca.OptionID AND ca.QuestionID = @QuestionID
            WHERE ai.AnswerID = @AnswerID AND ai.OptionID IS NOT NULL
        );

        DECLARE @SelectedWrong INT = (
            SELECT COUNT(DISTINCT ai.OptionID)
            FROM [OP].[tblAnswerItem] ai
            WHERE ai.AnswerID = @AnswerID
              AND ai.OptionID IS NOT NULL
              AND NOT EXISTS (
                  SELECT 1 FROM [OP].[tblQuestionCorrectAnswer] ca
                  WHERE ca.QuestionID = @QuestionID AND ca.OptionID = ai.OptionID
              )
        );

        DECLARE @Calc DECIMAL(10,4) = CAST(@SelectedCorrect - @SelectedWrong AS DECIMAL(10,4)) / CAST(@TotalCorrect AS DECIMAL(10,4));
        IF @Calc < 0 SET @Calc = 0.0000;
        IF @Calc > 1 SET @Calc = 1.0000;
        SET @Ratio = @Calc;
    END
    ELSE IF @TypeCode = 'order'
    BEGIN
        DECLARE @TotalOrder INT = (
            SELECT COUNT(DISTINCT OptionID)
            FROM [OP].[tblQuestionCorrectAnswer]
            WHERE QuestionID = @QuestionID AND OptionID IS NOT NULL AND SortIndex IS NOT NULL
        );
        IF @TotalOrder = 0 RETURN 0.0000;

        -- Egy OptionID és egy SortIndex pozíció is legfeljebb egyszer számíthat
        DECLARE @CorrectOrder INT = (
            SELECT COUNT(*)
            FROM (
                SELECT ai.OptionID, ai.SortIndex,
                       ROW_NUMBER() OVER (PARTITION BY ai.OptionID ORDER BY ai.id ASC) AS RnOpt,
                       ROW_NUMBER() OVER (PARTITION BY ai.SortIndex ORDER BY ai.id ASC) AS RnPos
                FROM [OP].[tblAnswerItem] ai
                WHERE ai.AnswerID = @AnswerID AND ai.OptionID IS NOT NULL AND ai.SortIndex IS NOT NULL
            ) dedup
            JOIN [OP].[tblQuestionCorrectAnswer] ca
              ON dedup.OptionID = ca.OptionID AND dedup.SortIndex = ca.SortIndex AND ca.QuestionID = @QuestionID
            WHERE dedup.RnOpt = 1 AND dedup.RnPos = 1
        );

        DECLARE @OrderCalc DECIMAL(10,4) = CAST(@CorrectOrder AS DECIMAL(10,4)) / CAST(@TotalOrder AS DECIMAL(10,4));
        IF @OrderCalc < 0 SET @OrderCalc = 0.0000;
        IF @OrderCalc > 1 SET @OrderCalc = 1.0000;
        SET @Ratio = @OrderCalc;
    END
    ELSE IF @TypeCode = 'match'
    BEGIN
        DECLARE @TotalMatch INT = (
            SELECT COUNT(DISTINCT OptionID)
            FROM [OP].[tblQuestionCorrectAnswer]
            WHERE QuestionID = @QuestionID AND OptionID IS NOT NULL AND MatchOptionID IS NOT NULL
        );
        IF @TotalMatch = 0 RETURN 0.0000;

        DECLARE @CorrectMatch INT = (
            SELECT COUNT(*)
            FROM (
                SELECT ai.OptionID, ai.MatchOptionID,
                       ROW_NUMBER() OVER (PARTITION BY ai.OptionID ORDER BY ai.id ASC) AS RnOpt
                FROM [OP].[tblAnswerItem] ai
                WHERE ai.AnswerID = @AnswerID AND ai.OptionID IS NOT NULL AND ai.MatchOptionID IS NOT NULL
            ) dedup
            JOIN [OP].[tblQuestionCorrectAnswer] ca
              ON dedup.OptionID = ca.OptionID AND dedup.MatchOptionID = ca.MatchOptionID AND ca.QuestionID = @QuestionID
            WHERE dedup.RnOpt = 1
        );

        DECLARE @MatchCalc DECIMAL(10,4) = CAST(@CorrectMatch AS DECIMAL(10,4)) / CAST(@TotalMatch AS DECIMAL(10,4));
        IF @MatchCalc < 0 SET @MatchCalc = 0.0000;
        IF @MatchCalc > 1 SET @MatchCalc = 1.0000;
        SET @Ratio = @MatchCalc;
    END
    ELSE IF @TypeCode = 'category'
    BEGIN
        DECLARE @TotalCat INT = (
            SELECT COUNT(DISTINCT OptionID)
            FROM [OP].[tblQuestionCorrectAnswer]
            WHERE QuestionID = @QuestionID AND OptionID IS NOT NULL AND MatchOptionID IS NOT NULL
        );
        IF @TotalCat = 0 RETURN 0.0000;

        DECLARE @CorrectCat INT = (
            SELECT COUNT(*)
            FROM (
                SELECT ai.OptionID, ai.MatchOptionID,
                       ROW_NUMBER() OVER (PARTITION BY ai.OptionID ORDER BY ai.id ASC) AS RnOpt
                FROM [OP].[tblAnswerItem] ai
                WHERE ai.AnswerID = @AnswerID AND ai.OptionID IS NOT NULL AND ai.MatchOptionID IS NOT NULL
            ) dedup
            JOIN [OP].[tblQuestionCorrectAnswer] ca
              ON dedup.OptionID = ca.OptionID AND ca.QuestionID = @QuestionID
            LEFT JOIN [OP].[tblQuestionOption] qoSub
              ON qoSub.id = dedup.MatchOptionID AND qoSub.QuestionID = @QuestionID AND qoSub.ListType = 'right'
            LEFT JOIN [OP].[tblQuestionOption] qoCorr
              ON qoCorr.id = ca.MatchOptionID AND qoCorr.QuestionID = @QuestionID AND qoCorr.ListType = 'right'
            WHERE dedup.RnOpt = 1
              AND (
                  dedup.MatchOptionID = ca.MatchOptionID
                  OR (
                      qoSub.id IS NOT NULL AND qoCorr.id IS NOT NULL
                      AND NULLIF(LTRIM(RTRIM(qoSub.Value)), N'') IS NOT NULL
                      AND LOWER(LTRIM(RTRIM(qoSub.Value))) = LOWER(LTRIM(RTRIM(qoCorr.Value)))
                  )
              )
        );

        DECLARE @CatCalc DECIMAL(10,4) = CAST(@CorrectCat AS DECIMAL(10,4)) / CAST(@TotalCat AS DECIMAL(10,4));
        IF @CatCalc < 0 SET @CatCalc = 0.0000;
        IF @CatCalc > 1 SET @CatCalc = 1.0000;
        SET @Ratio = @CatCalc;
    END
    ELSE
    BEGIN
        -- freetext kiértékelése C#-ban történik (Unicode/ékezet/fuzzy port); ismeretlen/no_options = 0.0000
        SET @Ratio = 0.0000;
    END

    IF @Ratio < 0.0000 SET @Ratio = 0.0000;
    IF @Ratio > 1.0000 SET @Ratio = 1.0000;
    RETURN @Ratio;
END
GO
