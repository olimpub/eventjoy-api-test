SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [AP].[spJoinGuest]
    @EventID       BIGINT,
    @DeviceKey     NVARCHAR(128),
    @Nickname      NVARCHAR(100) = NULL,
    @NewGuestToken NVARCHAR(128),
    @ExpiresAtUtc  DATETIMEOFFSET(0)
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @Now DATETIMEOFFSET(0) = SYSDATETIMEOFFSET();
    SET @DeviceKey = NULLIF(LOWER(LTRIM(RTRIM(@DeviceKey))), N'');
    SET @NewGuestToken = NULLIF(LTRIM(RTRIM(@NewGuestToken)), N'');

    IF @EventID IS NULL OR @EventID <= 0
    BEGIN
        SELECT CAST(-1 AS INT) AS ReturnValue,
               N'Érvénytelen EventId.' AS ReturnDescription,
               N'InvalidEventId' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
        RETURN;
    END

    IF @DeviceKey IS NULL OR LEN(@DeviceKey) > 128
    BEGIN
        SELECT CAST(-1 AS INT) AS ReturnValue,
               N'Hiányzó vagy érvénytelen DeviceId.' AS ReturnDescription,
               N'InvalidDeviceId' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
        RETURN;
    END

    IF NOT EXISTS (SELECT 1 FROM [EJ].[tblEvent] WHERE id = @EventID AND ActiveFlg = 1)
    BEGIN
        SELECT CAST(-404 AS INT) AS ReturnValue,
               N'Az esemény nem található.' AS ReturnDescription,
               N'EventNotFound' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
        RETURN;
    END

    DECLARE @GuestId BIGINT = NULL;
    DECLARE @ExistingNickname NVARCHAR(20) = NULL;
    DECLARE @ExistingToken NVARCHAR(128) = NULL;
    DECLARE @ExistingExpires DATETIMEOFFSET(0) = NULL;

    BEGIN TRY
        BEGIN TRANSACTION;

        -- 1. Existing device on this event -> return existing nickname & token (sliding expiry)
        SELECT TOP 1
            @GuestId          = g.Id,
            @ExistingNickname = g.Nickname,
            @ExistingToken    = g.GuestToken,
            @ExistingExpires  = g.ExpiresAtUtc
        FROM [AP].[Guests] g WITH (UPDLOCK, HOLDLOCK)
        WHERE g.EventId = @EventID
          AND g.DeviceKey = @DeviceKey
          AND g.ActiveFlg = 1;

        IF @GuestId IS NOT NULL
        BEGIN
            DECLARE @EffectiveExpires DATETIMEOFFSET(0) = CASE
                WHEN @ExistingExpires < @ExpiresAtUtc THEN @ExpiresAtUtc
                ELSE @ExistingExpires
            END;
            DECLARE @EffectiveToken NVARCHAR(128) = COALESCE(NULLIF(@ExistingToken, N''), @NewGuestToken);

            UPDATE [AP].[Guests]
            SET GuestToken   = @EffectiveToken,
                ExpiresAtUtc = @EffectiveExpires,
                LastSeenAt   = @Now
            WHERE Id = @GuestId;

            COMMIT TRANSACTION;

            SELECT CAST(1 AS INT) AS ReturnValue,
                   N'Sikeres visszacsatlakozás.' AS ReturnDescription,
                   CAST(NULL AS NVARCHAR(50)) AS ErrorCode,
                   @GuestId AS GuestId,
                   @EventID AS EventId,
                   @DeviceKey AS DeviceKey,
                   @ExistingNickname AS Nickname,
                   @EffectiveToken AS GuestToken,
                   @EffectiveExpires AS ExpiresAtUtc,
                   CAST(1 AS BIT) AS Rejoined;
            RETURN;
        END

        -- 2. New guest: validate Nickname (2..20 trimmed)
        DECLARE @TrimmedNick NVARCHAR(100) = LTRIM(RTRIM(ISNULL(@Nickname, N'')));
        DECLARE @NickLen INT = DATALENGTH(@TrimmedNick) / 2;

        IF @NickLen < 2 OR @NickLen > 20
        BEGIN
            ROLLBACK TRANSACTION;
            SELECT CAST(-1 AS INT) AS ReturnValue,
                   N'A becenév 2 és 20 karakter között lehet.' AS ReturnDescription,
                   N'InvalidNickname' AS ErrorCode,
                   CAST(NULL AS BIGINT) AS GuestId,
                   CAST(NULL AS BIGINT) AS EventId,
                   CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
                   CAST(NULL AS NVARCHAR(20)) AS Nickname,
                   CAST(NULL AS NVARCHAR(128)) AS GuestToken,
                   CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
                   CAST(0 AS BIT) AS Rejoined;
            RETURN;
        END

        DECLARE @Nick20 NVARCHAR(20) = CAST(@TrimmedNick AS NVARCHAR(20));
        DECLARE @NormNick NVARCHAR(20) = LOWER(@Nick20);

        -- 3. Uniqueness per event -> 409 Conflict
        IF EXISTS (
            SELECT 1
            FROM [AP].[Guests] g WITH (UPDLOCK, HOLDLOCK)
            WHERE g.EventId = @EventID
              AND g.NormalizedNickname = @NormNick
              AND g.ActiveFlg = 1
        )
        BEGIN
            ROLLBACK TRANSACTION;
            SELECT CAST(-409 AS INT) AS ReturnValue,
                   N'Ez a becenév már foglalt ezen az eseményen. Válassz másikat!' AS ReturnDescription,
                   N'NicknameTaken' AS ErrorCode,
                   CAST(NULL AS BIGINT) AS GuestId,
                   CAST(NULL AS BIGINT) AS EventId,
                   CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
                   CAST(NULL AS NVARCHAR(20)) AS Nickname,
                   CAST(NULL AS NVARCHAR(128)) AS GuestToken,
                   CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
                   CAST(0 AS BIT) AS Rejoined;
            RETURN;
        END

        INSERT INTO [AP].[Guests] (
            EventId, DeviceKey, Nickname, NormalizedNickname, GuestToken, ExpiresAtUtc, ActiveFlg, CreatedAt, LastSeenAt
        )
        VALUES (
            @EventID, @DeviceKey, @Nick20, @NormNick, @NewGuestToken, @ExpiresAtUtc, 1, @Now, @Now
        );
        SET @GuestId = SCOPE_IDENTITY();

        COMMIT TRANSACTION;

        SELECT CAST(1 AS INT) AS ReturnValue,
               N'Sikeres csatlakozás.' AS ReturnDescription,
               CAST(NULL AS NVARCHAR(50)) AS ErrorCode,
               @GuestId AS GuestId,
               @EventID AS EventId,
               @DeviceKey AS DeviceKey,
               @Nick20 AS Nickname,
               @NewGuestToken AS GuestToken,
               @ExpiresAtUtc AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

        IF ERROR_NUMBER() IN (2601, 2627)
        BEGIN
            -- Re-check if same DeviceKey won race; otherwise nickname collision
            SELECT TOP 1
                @GuestId          = g.Id,
                @ExistingNickname = g.Nickname,
                @ExistingToken    = g.GuestToken,
                @ExistingExpires  = g.ExpiresAtUtc
            FROM [AP].[Guests] g
            WHERE g.EventId = @EventID
              AND g.DeviceKey = @DeviceKey
              AND g.ActiveFlg = 1;

            IF @GuestId IS NOT NULL
            BEGIN
                SELECT CAST(1 AS INT) AS ReturnValue,
                       N'Sikeres visszacsatlakozás.' AS ReturnDescription,
                       CAST(NULL AS NVARCHAR(50)) AS ErrorCode,
                       @GuestId AS GuestId,
                       @EventID AS EventId,
                       @DeviceKey AS DeviceKey,
                       @ExistingNickname AS Nickname,
                       @ExistingToken AS GuestToken,
                       @ExistingExpires AS ExpiresAtUtc,
                       CAST(1 AS BIT) AS Rejoined;
                RETURN;
            END

            SELECT CAST(-409 AS INT) AS ReturnValue,
                   N'Ez a becenév már foglalt ezen az eseményen. Válassz másikat!' AS ReturnDescription,
                   N'NicknameTaken' AS ErrorCode,
                   CAST(NULL AS BIGINT) AS GuestId,
                   CAST(NULL AS BIGINT) AS EventId,
                   CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
                   CAST(NULL AS NVARCHAR(20)) AS Nickname,
                   CAST(NULL AS NVARCHAR(128)) AS GuestToken,
                   CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
                   CAST(0 AS BIT) AS Rejoined;
            RETURN;
        END

        SELECT CAST(-1 AS INT) AS ReturnValue,
               ERROR_MESSAGE() AS ReturnDescription,
               N'ServerError' AS ErrorCode,
               CAST(NULL AS BIGINT) AS GuestId,
               CAST(NULL AS BIGINT) AS EventId,
               CAST(NULL AS NVARCHAR(128)) AS DeviceKey,
               CAST(NULL AS NVARCHAR(20)) AS Nickname,
               CAST(NULL AS NVARCHAR(128)) AS GuestToken,
               CAST(NULL AS DATETIMEOFFSET(0)) AS ExpiresAtUtc,
               CAST(0 AS BIT) AS Rejoined;
    END CATCH
END
GO
