using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Data;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Claims;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Azure;
using Azure.Messaging.ServiceBus;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace EventJoy.Api
{
    /// <summary>
    /// Afterparty DJ YouTube search &amp; MP3 import-to-setlist endpoints.
    /// - GET  /api/ap/youtube/search?eventId=&amp;q=
    /// - POST /api/ap/youtube/import-setlist
    /// </summary>
    public class AfterpartyYouTubeEndpoints
    {
        private const int MaxQueryLength = 200;
        private const int MaxTitleLength = 250;
        private const int MaxArtistLength = 250;
        private const int DefaultSearchMaxResults = 10;
        private const int MaxSearchMaxResults = 20;
        private const int DefaultGuestRateLimitCount = 8;
        private const int DefaultGuestRateLimitWindowMinutes = 10;
        private const int DefaultSearchCacheHours = 24;
        private const int DefaultYtDlpTimeoutSeconds = 90;
        private const int MinYtDlpTimeoutSeconds = 15;
        private const int MaxYtDlpTimeoutSeconds = 240;

        // Pre-conversion download guard (slightly above 20MB to avoid rejecting e.g. 21MB opus/webm that transcodes < 20MB MP3;
        // final MP3 is strictly enforced <= AfterpartyMediaEndpoints.MaxAudioSizeBytes = 20 MB).
        private const string YtDlpMaxDownloadFilesize = "25M";

        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };

        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly string _jwtSecret;
        private readonly string _storageConnectionString;
        private readonly string? _allowedApMediaBlobBaseUrl;
        private readonly ServiceBusClient? _serviceBusClient;
        private readonly AfterpartyYouTubeResolver _youTubeResolver;
        private readonly string? _configuredYtDlpPath;
        private readonly string? _configuredFfmpegLocation;
        private readonly string? _configuredYtDlpCookiesPath;
        private readonly string _ytDlpAudioQuality;
        private readonly int _ytDlpTimeoutSeconds;
        private readonly int _guestRateLimitCount;
        private readonly int _guestRateLimitWindowMinutes;
        private readonly int _searchCacheHours;

        public AfterpartyYouTubeEndpoints(ILoggerFactory loggerFactory, IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<AfterpartyYouTubeEndpoints>();
            var configuration = serviceProvider.GetService<IConfiguration>();
            _connectionString = ReadConfigValue(configuration, "SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString app setting is missing.");
            _jwtSecret = ReadConfigValue(configuration, "JwtSecret")
                ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";
            _storageConnectionString = ReadConfigValue(configuration, "AzureWebJobsStorage")
                ?? string.Empty;
            string? apMediaBlobHost = ReadConfigValue(configuration, "ApMediaBlobHost");
            _allowedApMediaBlobBaseUrl = AfterpartyMediaEndpoints.ResolveAllowedBlobBaseUrl(apMediaBlobHost, _storageConnectionString);
            _serviceBusClient = serviceProvider.GetService<ServiceBusClient>();
            _youTubeResolver = serviceProvider.GetService<AfterpartyYouTubeResolver>()
                ?? new AfterpartyYouTubeResolver(loggerFactory.CreateLogger<AfterpartyYouTubeResolver>(), configuration);

            _configuredYtDlpPath = ReadConfigValue(configuration, "ApYtDlpPath");
            _configuredFfmpegLocation = ReadConfigValue(configuration, "ApFfmpegLocation");
            _configuredYtDlpCookiesPath = ReadConfigValue(configuration, "ApYtDlpCookiesPath");

            string? rawQuality = ReadConfigValue(configuration, "ApYtDlpAudioQuality");
            _ytDlpAudioQuality = IsValidAudioQuality(rawQuality) ? rawQuality! : "5";

            string? rawTimeout = ReadConfigValue(configuration, "ApYtDlpTimeoutSeconds");
            if (int.TryParse(rawTimeout, out int parsedTimeout))
            {
                _ytDlpTimeoutSeconds = Math.Clamp(parsedTimeout, MinYtDlpTimeoutSeconds, MaxYtDlpTimeoutSeconds);
            }
            else
            {
                _ytDlpTimeoutSeconds = DefaultYtDlpTimeoutSeconds;
            }

            string? rawRateCount = ReadConfigValue(configuration, "ApYouTubeGuestRateLimitCount");
            _guestRateLimitCount = int.TryParse(rawRateCount, out int parsedRateCount) && parsedRateCount > 0
                ? parsedRateCount
                : DefaultGuestRateLimitCount;

            string? rawRateWin = ReadConfigValue(configuration, "ApYouTubeGuestRateLimitWindowMinutes");
            _guestRateLimitWindowMinutes = int.TryParse(rawRateWin, out int parsedRateWin) && parsedRateWin > 0
                ? parsedRateWin
                : DefaultGuestRateLimitWindowMinutes;

            string? rawCacheHrs = ReadConfigValue(configuration, "ApYouTubeSearchCacheHours");
            _searchCacheHours = int.TryParse(rawCacheHrs, out int parsedCacheHrs) && parsedCacheHrs > 0
                ? parsedCacheHrs
                : DefaultSearchCacheHours;
        }

        private sealed record CallerIdentity(
            int? UserId,
            string? DeviceKey,
            long? TokenEventId,
            bool IsSysadmin);

        private sealed record SpChangeResult(
            int ReturnValue,
            string ReturnDescription,
            string? ResultJson,
            List<(string TargetGroup, string EventName, string PayloadJson)> Outbox);

        private sealed record YtDlpDownloadResult(
            bool Success,
            HttpStatusCode FailureStatusCode,
            string? ErrorMessage,
            string? Mp3FilePath,
            long FileSizeBytes);

        private static string? ReadConfigValue(IConfiguration? configuration, string key)
        {
            string? value = configuration?[key];
            if (string.IsNullOrWhiteSpace(value))
            {
                value = Environment.GetEnvironmentVariable(key);
            }

            return string.IsNullOrWhiteSpace(value) ? null : value.Trim();
        }

        private static bool IsValidAudioQuality(string? quality)
        {
            if (string.IsNullOrWhiteSpace(quality) || quality.Length > 8)
            {
                return false;
            }

            // Accept yt-dlp VBR quality 0..9 or explicit bitrate like 128K / 192K
            if (quality.Length == 1 && quality[0] >= '0' && quality[0] <= '9')
            {
                return true;
            }

            if ((quality.EndsWith("K", StringComparison.OrdinalIgnoreCase) || quality.EndsWith("k", StringComparison.Ordinal)) &&
                int.TryParse(quality.Substring(0, quality.Length - 1), out int kbps) &&
                kbps >= 64 && kbps <= 320)
            {
                return true;
            }

            return false;
        }

        private static async Task<HttpResponseData> WriteEnvelopeAsync(
            HttpRequestData req,
            HttpStatusCode statusCode,
            int returnValue,
            string returnDescription,
            object? result2 = null,
            string? code = null)
        {
            object envelope = code != null
                ? new
                {
                    ReturnValue = returnValue,
                    ReturnDescription = returnDescription,
                    Code = code,
                    Result1 = new[]
                    {
                        new
                        {
                            ReturnValue = returnValue,
                            ReturnDescription = returnDescription
                        }
                    },
                    Result2 = result2
                }
                : new
                {
                    ReturnValue = returnValue,
                    ReturnDescription = returnDescription,
                    Result1 = new[]
                    {
                        new
                        {
                            ReturnValue = returnValue,
                            ReturnDescription = returnDescription
                        }
                    },
                    Result2 = result2
                };

            var response = req.CreateResponse(statusCode);
            response.Headers.Add("Content-Type", "application/json; charset=utf-8");
            await response.WriteStringAsync(JsonSerializer.Serialize(envelope, JsonOpts));
            return response;
        }

        private static CallerIdentity ExtractJwtIdentity(HttpRequestData req, string jwtSecret)
        {
            var principal = JwtValidator.ValidateTokenAndGetPrincipal(req, jwtSecret);
            if (principal == null)
            {
                return new CallerIdentity(null, null, null, false);
            }

            int? userId = null;
            var userIdClaim = principal.FindFirst(ClaimTypes.NameIdentifier);
            if (userIdClaim != null && int.TryParse(userIdClaim.Value, out int parsedUserId))
            {
                userId = parsedUserId;
            }

            string? deviceKey = principal.FindFirst("DeviceId")?.Value;
            if (string.IsNullOrWhiteSpace(deviceKey) && req.Headers.TryGetValues("X-Device-Key", out var dkHeaders))
            {
                deviceKey = dkHeaders.FirstOrDefault();
            }
            deviceKey = string.IsNullOrWhiteSpace(deviceKey) ? null : deviceKey.Trim().ToLowerInvariant();

            long? tokenEventId = null;
            var eventIdClaim = principal.FindFirst("EventId")?.Value;
            if (!string.IsNullOrWhiteSpace(eventIdClaim) && long.TryParse(eventIdClaim, out long parsedEventId) && parsedEventId > 0)
            {
                tokenEventId = parsedEventId;
            }

            bool isSysadmin = JwtValidator.IsSysadmin(principal);
            return new CallerIdentity(userId, deviceKey, tokenEventId, isSysadmin);
        }

        private static HttpStatusCode MapSqlErrorStatus(int sqlReturnValue)
        {
            return sqlReturnValue switch
            {
                -401 => HttpStatusCode.Unauthorized,
                -403 => HttpStatusCode.Forbidden,
                -404 => HttpStatusCode.NotFound,
                -409 => HttpStatusCode.Conflict,
                _ => HttpStatusCode.BadRequest
            };
        }

        private static async Task<bool> IsUserDjAsync(SqlConnection conn, int userId, long eventId, CancellationToken ct)
        {
            const string sql = @"
                SELECT TOP 1 1
                FROM [EJ].[tblEvent] e
                INNER JOIN [EJ].[tblEventUser] eu ON eu.EventID = e.id
                LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                WHERE e.id = @EventID
                  AND e.ActiveFlg = 1
                  AND eu.UserID = @UserID
                  AND eu.ActiveFlg = 1
                  AND (
                      r.RoleTypeID IN (1, 2)
                      OR r.id = 7
                      OR LOWER(LTRIM(RTRIM(ISNULL(r.Code, N'')))) IN (
                          N'organizer', N'host', N'owner',
                          N'game_master', N'gamemaster', N'quizmaster', N'qm',
                          N'staff', N'contributor', N'dj'
                      )
                  );";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@UserID", userId);
            cmd.Parameters.AddWithValue("@EventID", eventId);

            var result = await cmd.ExecuteScalarAsync(ct);
            return result != null && result != DBNull.Value;
        }

        private static async Task<bool> IsUserEventMemberAsync(SqlConnection conn, int userId, long eventId, CancellationToken ct)
        {
            const string sql = @"
                SELECT TOP 1 1
                FROM [EJ].[tblEvent] e
                INNER JOIN [EJ].[tblEventUser] eu ON eu.EventID = e.id
                WHERE e.id = @EventID
                  AND e.ActiveFlg = 1
                  AND eu.UserID = @UserID
                  AND eu.ActiveFlg = 1;";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@UserID", userId);
            cmd.Parameters.AddWithValue("@EventID", eventId);

            var result = await cmd.ExecuteScalarAsync(ct);
            return result != null && result != DBNull.Value;
        }

        private async Task<(bool Allowed, int RetryAfterSeconds)> CheckAndRecordGuestRateLimitAsync(
            SqlConnection conn,
            long eventId,
            string actorKey,
            CancellationToken ct)
        {
            const string sql = @"
SET XACT_ABORT ON;
BEGIN TRANSACTION;

DECLARE @Now DATETIMEOFFSET(0) = SYSDATETIMEOFFSET();
DECLARE @Cutoff DATETIMEOFFSET(0) = DATEADD(MINUTE, -@WindowMinutes, @Now);

DELETE FROM [AP].[YouTubeSearchRateLimit]
WHERE EventId = @EventID
  AND ActorKey = @ActorKey
  AND RequestedAt < @Cutoff;

DECLARE @CurrentCount INT = 0;
DECLARE @OldestAt DATETIMEOFFSET(0) = NULL;

SELECT
    @CurrentCount = COUNT(*),
    @OldestAt = MIN(RequestedAt)
FROM [AP].[YouTubeSearchRateLimit] WITH (UPDLOCK, HOLDLOCK)
WHERE EventId = @EventID
  AND ActorKey = @ActorKey
  AND RequestedAt >= @Cutoff;

IF @CurrentCount >= @LimitCount
BEGIN
    DECLARE @RetrySec INT = DATEDIFF(SECOND, @Now, DATEADD(MINUTE, @WindowMinutes, @OldestAt));
    IF @RetrySec IS NULL OR @RetrySec < 1 SET @RetrySec = 1;
    COMMIT TRANSACTION;
    SELECT CAST(0 AS BIT) AS Allowed, @RetrySec AS RetryAfterSeconds;
    RETURN;
END

INSERT INTO [AP].[YouTubeSearchRateLimit] (EventId, ActorKey, RequestedAt)
VALUES (@EventID, @ActorKey, @Now);

COMMIT TRANSACTION;
SELECT CAST(1 AS BIT) AS Allowed, CAST(0 AS INT) AS RetryAfterSeconds;";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@EventID", eventId);
            cmd.Parameters.AddWithValue("@ActorKey", actorKey);
            cmd.Parameters.AddWithValue("@LimitCount", _guestRateLimitCount);
            cmd.Parameters.AddWithValue("@WindowMinutes", _guestRateLimitWindowMinutes);

            using var reader = await cmd.ExecuteReaderAsync(ct);
            if (await reader.ReadAsync(ct))
            {
                bool allowed = Convert.ToBoolean(reader.GetValue(0));
                int retryAfter = Convert.ToInt32(reader.GetValue(1));
                return (allowed, retryAfter);
            }

            return (true, 0);
        }

        private static async Task<List<YouTubeSearchItem>?> TryGetCachedSearchAsync(
            SqlConnection conn,
            string normalizedQuery,
            int maxResults,
            CancellationToken ct)
        {
            const string sql = @"
                SELECT TOP 1 ItemsJson
                FROM [AP].[YouTubeSearchCache]
                WHERE NormalizedQuery = @NormQuery
                  AND MaxResults = @MaxResults
                  AND ExpiresAtUtc > SYSDATETIMEOFFSET();";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@NormQuery", normalizedQuery);
            cmd.Parameters.AddWithValue("@MaxResults", maxResults);

            var raw = await cmd.ExecuteScalarAsync(ct);
            if (raw == null || raw == DBNull.Value)
            {
                return null;
            }

            try
            {
                return JsonSerializer.Deserialize<List<YouTubeSearchItem>>(raw.ToString() ?? "[]", JsonOpts);
            }
            catch
            {
                return null;
            }
        }

        private async Task SaveCachedSearchAsync(
            SqlConnection conn,
            string normalizedQuery,
            int maxResults,
            List<YouTubeSearchItem> items,
            CancellationToken ct)
        {
            try
            {
                string itemsJson = JsonSerializer.Serialize(items, JsonOpts);
                const string sql = @"
                    DECLARE @Now DATETIMEOFFSET(0) = SYSDATETIMEOFFSET();
                    DECLARE @Exp DATETIMEOFFSET(0) = DATEADD(HOUR, @CacheHours, @Now);

                    IF EXISTS (SELECT 1 FROM [AP].[YouTubeSearchCache] WHERE NormalizedQuery = @NormQuery AND MaxResults = @MaxResults)
                    BEGIN
                        UPDATE [AP].[YouTubeSearchCache]
                        SET ItemsJson = @ItemsJson,
                            CreatedAtUtc = @Now,
                            ExpiresAtUtc = @Exp
                        WHERE NormalizedQuery = @NormQuery AND MaxResults = @MaxResults;
                    END
                    ELSE
                    BEGIN
                        INSERT INTO [AP].[YouTubeSearchCache] (NormalizedQuery, MaxResults, ItemsJson, CreatedAtUtc, ExpiresAtUtc)
                        VALUES (@NormQuery, @MaxResults, @ItemsJson, @Now, @Exp);
                    END";

                using var cmd = new SqlCommand(sql, conn);
                cmd.Parameters.AddWithValue("@NormQuery", normalizedQuery);
                cmd.Parameters.AddWithValue("@MaxResults", maxResults);
                cmd.Parameters.AddWithValue("@ItemsJson", itemsJson);
                cmd.Parameters.AddWithValue("@CacheHours", _searchCacheHours);
                await cmd.ExecuteNonQueryAsync(ct);
            }
            catch (Exception ex)
            {
                _logger.LogWarning(ex, "Failed to persist YouTube search cache for NormalizedQuery='{NormQuery}'", normalizedQuery);
            }
        }

        private static bool TryGetPropertyIgnoreCase(JsonElement element, string propertyName, out JsonElement value)
        {
            if (element.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in element.EnumerateObject())
                {
                    if (string.Equals(prop.Name, propertyName, StringComparison.OrdinalIgnoreCase))
                    {
                        value = prop.Value;
                        return true;
                    }
                }
            }

            value = default;
            return false;
        }

        private static string? TryReadStringProperty(JsonElement root, string propertyName)
        {
            if (!TryGetPropertyIgnoreCase(root, propertyName, out var elem) || elem.ValueKind != JsonValueKind.String)
            {
                return null;
            }

            string? val = elem.GetString()?.Trim();
            return string.IsNullOrWhiteSpace(val) ? null : val;
        }

        private static bool TryReadOptionalPositiveInt64(JsonElement root, string propertyName, out long? parsedValue, out bool invalidValue)
        {
            parsedValue = null;
            invalidValue = false;

            if (!TryGetPropertyIgnoreCase(root, propertyName, out var elem) || elem.ValueKind == JsonValueKind.Null)
            {
                return false;
            }

            if (elem.ValueKind == JsonValueKind.Number && elem.TryGetInt64(out long numVal) && numVal > 0)
            {
                parsedValue = numVal;
                return true;
            }

            if (elem.ValueKind == JsonValueKind.String)
            {
                string? raw = elem.GetString()?.Trim();
                if (string.IsNullOrEmpty(raw))
                {
                    return false;
                }

                if (long.TryParse(raw, out long strVal) && strVal > 0)
                {
                    parsedValue = strVal;
                    return true;
                }
            }

            invalidValue = true;
            return false;
        }

        private static string Truncate(string? value, int maxLength)
        {
            if (string.IsNullOrEmpty(value))
            {
                return string.Empty;
            }

            string trimmed = value.Trim();
            return trimmed.Length <= maxLength ? trimmed : trimmed.Substring(0, maxLength).Trim();
        }

        // =====================================================================
        // 1. GET /api/ap/youtube/search?eventId=&q= — DJ / Organizer YouTube search
        //    - Guest token & non-DJ audience blocked with 403 GuestYouTubeSearchDisabled
        //    - 24h SQL cache on normalized query
        //    - AlreadyOn ("Setlist" | "Wishlist" | null) annotation per item
        // =====================================================================
        [Function("SearchAfterpartyYouTube")]
        public async Task<HttpResponseData> SearchAfterpartyYouTube(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/youtube/search")] HttpRequestData req)
        {
            CancellationToken ct = req.FunctionContext.CancellationToken;
            var identity = ExtractJwtIdentity(req, _jwtSecret);

            if (identity.UserId == null)
            {
                var guest = await AfterpartyGuestAuth.TryAuthenticateGuestAsync(_connectionString, req, ct);
                if (guest != null)
                {
                    return await WriteEnvelopeAsync(
                        req,
                        HttpStatusCode.Forbidden,
                        -1,
                        "Vendégként a YouTube keresés nem elérhető. Használd a katalógust vagy a zenei keresőt!",
                        new { Code = "GuestYouTubeSearchDisabled" },
                        "GuestYouTubeSearchDisabled");
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt hitelesítési token!");
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? eventIdRaw = queryDict["eventId"] ?? queryDict["eventID"];
            if (string.IsNullOrWhiteSpace(eventIdRaw) || !long.TryParse(eventIdRaw.Trim(), out long eventId) || eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen vagy hiányzó eventId paraméter.");
            }

            if (identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            string? searchQuery = (queryDict["q"] ?? queryDict["query"])?.Trim();
            if (string.IsNullOrWhiteSpace(searchQuery))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A keresési kifejezés (q) megadása kötelező.");
            }

            if (searchQuery.Length > MaxQueryLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, $"A keresési kifejezés legfeljebb {MaxQueryLength} karakter lehet.");
            }

            int maxResults = DefaultSearchMaxResults;
            string? maxResultsRaw = queryDict["maxResults"];
            if (!string.IsNullOrWhiteSpace(maxResultsRaw))
            {
                if (!int.TryParse(maxResultsRaw.Trim(), out int parsedMax) || parsedMax <= 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen maxResults paraméter.");
                }
                maxResults = Math.Min(parsedMax, MaxSearchMaxResults);
            }

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync(ct);

                bool isDj = identity.IsSysadmin || await IsUserDjAsync(conn, identity.UserId!.Value, eventId, ct);
                if (!isDj)
                {
                    bool isMember = await IsUserEventMemberAsync(conn, identity.UserId!.Value, eventId, ct);
                    if (!isMember)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nem vagy résztvevője ennek az eseménynek.");
                    }

                    return await WriteEnvelopeAsync(
                        req,
                        HttpStatusCode.Forbidden,
                        -1,
                        "Vendégként a YouTube keresés nem elérhető. Használd a katalógust vagy a zenei keresőt!",
                        new { Code = "GuestYouTubeSearchDisabled" },
                        "GuestYouTubeSearchDisabled");
                }

                string normalizedQuery = AfterpartyTrackNormalizer.NormalizeSearchQuery(searchQuery);
                bool fromCache = false;
                List<YouTubeSearchItem>? rawItems = null;

                if (!string.IsNullOrWhiteSpace(normalizedQuery))
                {
                    rawItems = await TryGetCachedSearchAsync(conn, normalizedQuery, maxResults, ct);
                    if (rawItems != null)
                    {
                        fromCache = true;
                    }
                }

                if (rawItems == null)
                {
                    if (!_youTubeResolver.IsConfigured)
                    {
                        return await WriteEnvelopeAsync(
                            req,
                            HttpStatusCode.ServiceUnavailable,
                            -1,
                            "YouTube API nincs konfigurálva.",
                            new { Code = "YouTubeQuota" },
                            "YouTubeQuota");
                    }

                    var searchResult = await _youTubeResolver.SearchVideosAsync(searchQuery, maxResults, ct);
                    if (!searchResult.Success)
                    {
                        bool isQuota = searchResult.IsQuotaError ||
                            searchResult.UpstreamStatusCode == HttpStatusCode.TooManyRequests ||
                            searchResult.UpstreamStatusCode == HttpStatusCode.Forbidden;

                        HttpStatusCode mappedStatus = searchResult.UpstreamStatusCode switch
                        {
                            HttpStatusCode.BadRequest => HttpStatusCode.BadRequest,
                            HttpStatusCode.TooManyRequests => HttpStatusCode.TooManyRequests,
                            HttpStatusCode.Forbidden => HttpStatusCode.ServiceUnavailable,
                            null => HttpStatusCode.ServiceUnavailable,
                            var code when (int)code >= 500 => HttpStatusCode.ServiceUnavailable,
                            _ => HttpStatusCode.BadGateway
                        };

                        return await WriteEnvelopeAsync(
                            req,
                            mappedStatus,
                            -1,
                            searchResult.ErrorMessage ?? "YouTube keresés sikertelen.",
                            isQuota ? new { Code = "YouTubeQuota" } : null,
                            isQuota ? "YouTubeQuota" : null);
                    }

                    rawItems = searchResult.Items;
                    if (!string.IsNullOrWhiteSpace(normalizedQuery))
                    {
                        await SaveCachedSearchAsync(conn, normalizedQuery, maxResults, rawItems, ct);
                    }
                }

                // Annotate items with AlreadyOn ("Setlist" | "Wishlist" | null)
                var listingSnapshot = await AfterpartyTrackNormalizer.LoadSessionListingSnapshotAsync(conn, eventId, ct);
                var enrichedItems = rawItems.Select(item =>
                {
                    var (parsedArtist, parsedTitle) = AfterpartyYouTubeResolver.ParseArtistAndTitle(item.Title, item.ChannelTitle);
                    string? alreadyOn = listingSnapshot.ResolveAlreadyOn(
                        youTubeVideoId: item.VideoId,
                        artist: parsedArtist,
                        title: parsedTitle);

                    return new
                    {
                        item.VideoId,
                        item.Title,
                        Artist = parsedArtist,
                        ParsedTitle = parsedTitle,
                        item.ChannelTitle,
                        item.DurationSeconds,
                        item.Duration,
                        item.ThumbnailUrl,
                        AlreadyOn = alreadyOn
                    };
                }).ToList();

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    EventId = eventId,
                    Query = searchQuery,
                    FromCache = fromCache,
                    Items = enrichedItems
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "SearchAfterpartyYouTube SQL error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.RequestTimeout, -1, "A kérés megszakadt.");
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "SearchAfterpartyYouTube error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2. POST /api/ap/youtube/import-setlist — Download MP3 -> Blob -> Setlist
        // =====================================================================
        [Function("ImportAfterpartyYouTubeToSetlist")]
        public async Task<HttpResponseData> ImportAfterpartyYouTubeToSetlist(
            [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "ap/youtube/import-setlist")] HttpRequestData req)
        {
            var identity = ExtractJwtIdentity(req, _jwtSecret);
            if (identity.UserId == null)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt bejelentkezési token!");
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? queryEventIdRaw = queryDict["eventId"] ?? queryDict["eventID"];
            long? queryEventId = null;
            if (!string.IsNullOrWhiteSpace(queryEventIdRaw))
            {
                if (!long.TryParse(queryEventIdRaw.Trim(), out long parsedQueryEventId) || parsedQueryEventId <= 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen eventId paraméter.");
                }
                queryEventId = parsedQueryEventId;
            }

            string body = await req.ReadAsStringAsync() ?? string.Empty;
            if (string.IsNullOrWhiteSpace(body))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Üres kérés: EventId és VideoId megadása kötelező.");
            }

            long? bodyEventId;
            long? wishId;
            string? rawVideoId;
            string? requestedTitle;
            string? requestedArtist;

            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind != JsonValueKind.Object)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen JSON objektum.");
                }

                TryReadOptionalPositiveInt64(doc.RootElement, "EventId", out bodyEventId, out bool invalidBodyEventId);
                if (invalidBodyEventId)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen EventId paraméter.");
                }

                TryReadOptionalPositiveInt64(doc.RootElement, "WishId", out wishId, out bool invalidWishId);
                if (invalidWishId)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen WishId paraméter.");
                }

                rawVideoId = TryReadStringProperty(doc.RootElement, "VideoId");
                requestedTitle = TryReadStringProperty(doc.RootElement, "Title");
                requestedArtist = TryReadStringProperty(doc.RootElement, "Artist");
            }
            catch (JsonException)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Hibás JSON formátum.");
            }

            if (queryEventId.HasValue && bodyEventId.HasValue && queryEventId.Value != bodyEventId.Value)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Az eventId query és a törzsben megadott EventId nem egyezik.");
            }

            long? resolvedEventId = bodyEventId ?? queryEventId;
            if (!resolvedEventId.HasValue || resolvedEventId.Value <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "EventId megadása kötelező.");
            }
            long eventId = resolvedEventId.Value;

            if (identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            string? videoId = AfterpartyYouTubeResolver.NormalizeVideoId(rawVideoId);
            if (string.IsNullOrWhiteSpace(videoId))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen vagy hiányzó YouTube VideoId.");
            }

            if (requestedTitle != null && requestedTitle.Length > MaxTitleLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, $"A Title legfeljebb {MaxTitleLength} karakter lehet.");
            }

            if (requestedArtist != null && requestedArtist.Length > MaxArtistLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, $"Az Artist legfeljebb {MaxArtistLength} karakter lehet.");
            }

            if (string.IsNullOrWhiteSpace(_storageConnectionString))
            {
                _logger.LogError("AzureWebJobsStorage is missing for ImportAfterpartyYouTubeToSetlist.");
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "A tárhely konfiguráció hiányzik.");
            }

            CancellationToken ct = req.FunctionContext.CancellationToken;
            string? tempDir = null;
            BlobClient? uploadedBlobClient = null;
            bool committedToSql = false;

            try
            {
                // Pre-flight DJ authorization, open session, and optional WishId validation BEFORE downloading audio
                using (var preConn = new SqlConnection(_connectionString))
                {
                    await preConn.OpenAsync(ct);

                    bool isDj = await IsUserDjAsync(preConn, identity.UserId.Value, eventId, ct);
                    if (!isDj)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nincs DJ vagy szervezői jogosultságod YouTube szám importálásához.");
                    }

                    long? openSessionId = await GetOpenSessionIdAsync(preConn, eventId, ct);
                    if (!openSessionId.HasValue)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Nincs nyitott afterparty szesszió.");
                    }

                    if (wishId.HasValue)
                    {
                        string? wishStatus = await GetWishStatusAsync(preConn, openSessionId.Value, wishId.Value, ct);
                        if (wishStatus == null)
                        {
                            return await WriteEnvelopeAsync(req, HttpStatusCode.NotFound, -1, "A kívánság nem található.");
                        }
                        if (!string.Equals(wishStatus, "Pending", StringComparison.OrdinalIgnoreCase))
                        {
                            return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Csak függőben lévő (Pending) kívánság fogadható el.");
                        }
                    }
                }

                // Step (a): Resolve Title / Artist / DurationSeconds via YouTube Data API v3 videos.list when needed or available
                string finalTitle = requestedTitle ?? string.Empty;
                string finalArtist = requestedArtist ?? string.Empty;
                int? durationSeconds = null;

                bool needsMetadata = string.IsNullOrWhiteSpace(finalTitle) || string.IsNullOrWhiteSpace(finalArtist);
                if (_youTubeResolver.IsConfigured)
                {
                    var videoLookup = await _youTubeResolver.GetVideoMetadataAsync(videoId, ct);
                    if (videoLookup.Success && videoLookup.NotFound)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.NotFound, -1, "A megadott YouTube videó nem található.");
                    }

                    if (videoLookup.Success && videoLookup.Video != null)
                    {
                        durationSeconds = videoLookup.Video.DurationSeconds;
                        if (needsMetadata)
                        {
                            var (parsedArtist, parsedTitle) = AfterpartyYouTubeResolver.ParseArtistAndTitle(
                                videoLookup.Video.Title,
                                videoLookup.Video.ChannelTitle);

                            if (string.IsNullOrWhiteSpace(finalTitle))
                            {
                                finalTitle = parsedTitle;
                            }
                            if (string.IsNullOrWhiteSpace(finalArtist))
                            {
                                finalArtist = parsedArtist;
                            }
                        }
                    }
                    else if (string.IsNullOrWhiteSpace(finalTitle))
                    {
                        _logger.LogWarning(
                            "YouTube videos.list metadata lookup failed for EventId={EventId}, VideoId={VideoId}; falling back to default title.",
                            eventId,
                            videoId);
                    }
                }
                else if (string.IsNullOrWhiteSpace(finalTitle))
                {
                    return await WriteEnvelopeAsync(
                        req,
                        HttpStatusCode.ServiceUnavailable,
                        -1,
                        "YouTube API nincs konfigurálva, ezért a Title megadása kötelező.");
                }

                if (string.IsNullOrWhiteSpace(finalTitle))
                {
                    finalTitle = $"YouTube ({videoId})";
                }

                finalTitle = Truncate(finalTitle, MaxTitleLength);
                finalArtist = Truncate(finalArtist, MaxArtistLength);

                // Step (b): Download & extract MP3 (max 20 MB) to temp directory via yt-dlp subprocess
                tempDir = Path.Combine(Path.GetTempPath(), $"ej-ap-yt-{Guid.NewGuid():N}");
                Directory.CreateDirectory(tempDir);

                var downloadResult = await DownloadAudioAsMp3Async(videoId, tempDir, ct);
                if (!downloadResult.Success || string.IsNullOrWhiteSpace(downloadResult.Mp3FilePath))
                {
                    return await WriteEnvelopeAsync(
                        req,
                        downloadResult.FailureStatusCode,
                        -1,
                        downloadResult.ErrorMessage ?? "A YouTube hangfájl letöltése sikertelen.");
                }

                // Step (c): Upload MP3 to ap-media/{EventId}/{guid}.mp3
                string fileName = $"{Guid.NewGuid():N}.mp3";
                string blobName = $"{eventId}/{fileName}";

                var blobServiceClient = new BlobServiceClient(_storageConnectionString);
                var containerClient = blobServiceClient.GetBlobContainerClient(AfterpartyMediaEndpoints.ContainerName);

                try
                {
                    await containerClient.CreateIfNotExistsAsync(PublicAccessType.Blob, cancellationToken: ct);
                }
                catch (RequestFailedException ex) when (
                    string.Equals(ex.ErrorCode, "PublicAccessNotPermitted", StringComparison.OrdinalIgnoreCase) ||
                    ex.Status == (int)HttpStatusCode.Conflict ||
                    ex.Status == (int)HttpStatusCode.Forbidden)
                {
                    await containerClient.CreateIfNotExistsAsync(cancellationToken: ct);
                }

                uploadedBlobClient = containerClient.GetBlobClient(blobName);
                await using (var mp3Stream = File.OpenRead(downloadResult.Mp3FilePath))
                {
                    await uploadedBlobClient.UploadAsync(
                        mp3Stream,
                        new BlobUploadOptions
                        {
                            HttpHeaders = new BlobHttpHeaders
                            {
                                ContentType = "audio/mpeg"
                            }
                        },
                        ct);
                }

                string blobUrl = !string.IsNullOrWhiteSpace(_allowedApMediaBlobBaseUrl)
                    ? $"{_allowedApMediaBlobBaseUrl.TrimEnd('/')}/{blobName}"
                    : uploadedBlobClient.Uri.GetLeftPart(UriPartial.Path);

                _logger.LogInformation(
                    "Uploaded YouTube MP3 for EventId={EventId}, VideoId={VideoId}, BlobName={BlobName}, SizeBytes={SizeBytes}",
                    eventId,
                    videoId,
                    blobName,
                    downloadResult.FileSizeBytes);

                // Step (d): Orchestrate Ap.CreateTrack + (Ap.AcceptWish OR Ap.AddTrackToSetlist) via [AP].[spChangeAfterparty]
                long trackId;
                long setlistItemId;
                long? sessionId = null;
                long? stateVersion = null;
                int? sortOrder = null;
                var allOutbox = new List<(string TargetGroup, string EventName, string PayloadJson)>();

                using (var sqlConn = new SqlConnection(_connectionString))
                {
                    await sqlConn.OpenAsync(ct);

                    var createTrackPayload = new Dictionary<string, object?>
                    {
                        ["Title"] = finalTitle,
                        ["Artist"] = finalArtist,
                        ["SourceType"] = "Local",
                        ["LocalFilePath"] = blobUrl,
                        ["YouTubeVideoId"] = videoId
                    };
                    if (durationSeconds.HasValue && durationSeconds.Value > 0)
                    {
                        createTrackPayload["DurationSeconds"] = durationSeconds.Value;
                    }

                    string createTrackJson = JsonSerializer.Serialize(new
                    {
                        EventID = eventId,
                        Action = "Ap.CreateTrack",
                        Payload = createTrackPayload
                    }, JsonOpts);

                    var createResult = await ExecuteSpChangeAfterpartyAsync(
                        sqlConn,
                        eventId,
                        identity,
                        "Ap.CreateTrack",
                        createTrackJson,
                        parsedYouTubeVideoId: videoId,
                        ct: ct);

                    if (createResult.ReturnValue != 1)
                    {
                        return await WriteEnvelopeAsync(
                            req,
                            MapSqlErrorStatus(createResult.ReturnValue),
                            -1,
                            createResult.ReturnDescription);
                    }

                    allOutbox.AddRange(createResult.Outbox);

                    long? parsedTrackId = ExtractTrackIdFromCreateResult(createResult.ResultJson);
                    if (!parsedTrackId.HasValue || parsedTrackId.Value <= 0)
                    {
                        _logger.LogError("Ap.CreateTrack succeeded without returning Track.Id for EventId={EventId}, VideoId={VideoId}", eventId, videoId);
                        return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "A zeneszám mentése sikertelen volt.");
                    }
                    trackId = parsedTrackId.Value;

                    string secondAction;
                    string secondJson;

                    if (wishId.HasValue)
                    {
                        secondAction = "Ap.AcceptWish";
                        secondJson = JsonSerializer.Serialize(new
                        {
                            EventID = eventId,
                            Action = secondAction,
                            Payload = new
                            {
                                WishId = wishId.Value,
                                TrackId = trackId
                            }
                        }, JsonOpts);
                    }
                    else
                    {
                        secondAction = "Ap.AddTrackToSetlist";
                        secondJson = JsonSerializer.Serialize(new
                        {
                            EventID = eventId,
                            Action = secondAction,
                            Payload = new
                            {
                                TrackId = trackId
                            }
                        }, JsonOpts);
                    }

                    var setlistResult = await ExecuteSpChangeAfterpartyAsync(
                        sqlConn,
                        eventId,
                        identity,
                        secondAction,
                        secondJson,
                        parsedYouTubeVideoId: null,
                        ct: ct);

                    if (setlistResult.ReturnValue != 1)
                    {
                        return await WriteEnvelopeAsync(
                            req,
                            MapSqlErrorStatus(setlistResult.ReturnValue),
                            -1,
                            setlistResult.ReturnDescription);
                    }

                    committedToSql = true;
                    allOutbox.AddRange(setlistResult.Outbox);

                    var parsedSetlist = ExtractSetlistIds(setlistResult.ResultJson);
                    if (!parsedSetlist.SetlistItemId.HasValue || parsedSetlist.SetlistItemId.Value <= 0)
                    {
                        _logger.LogError("{Action} succeeded without returning SetlistItemId for EventId={EventId}, TrackId={TrackId}", secondAction, eventId, trackId);
                        return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "A setlist elem létrehozása sikertelen volt.");
                    }

                    setlistItemId = parsedSetlist.SetlistItemId.Value;
                    sessionId = parsedSetlist.SessionId;
                    stateVersion = parsedSetlist.StateVersion;
                    sortOrder = parsedSetlist.SortOrder;
                }

                // Publish SignalR outbox messages via Service Bus (exact same pattern as AfterpartyEndpoints)
                await PublishSignalROutboxAsync(eventId, wishId.HasValue ? "Ap.AcceptWish" : "Ap.AddTrackToSetlist", allOutbox, ct);

                // Step (e): Return standard Result2 envelope
                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    EventId = eventId,
                    SessionId = sessionId,
                    StateVersion = stateVersion,
                    TrackId = trackId,
                    SetlistItemId = setlistItemId,
                    SortOrder = sortOrder,
                    WishId = wishId,
                    VideoId = videoId,
                    Title = finalTitle,
                    Artist = finalArtist,
                    DurationSeconds = durationSeconds,
                    SourceType = "Local",
                    BlobUrl = blobUrl,
                    LocalFilePath = blobUrl,
                    FileSizeBytes = downloadResult.FileSizeBytes
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "ImportAfterpartyYouTubeToSetlist SQL error for EventId={EventId}, VideoId={VideoId}", eventId, videoId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.RequestTimeout, -1, "A kérés megszakadt.");
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "ImportAfterpartyYouTubeToSetlist error for EventId={EventId}, VideoId={VideoId}", eventId, videoId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt a YouTube importálás során.");
            }
            finally
            {
                // Clean up orphaned blob if upload succeeded but SQL commit failed
                if (!committedToSql && uploadedBlobClient != null)
                {
                    try
                    {
                        await uploadedBlobClient.DeleteIfExistsAsync(DeleteSnapshotsOption.IncludeSnapshots);
                    }
                    catch (Exception cleanupEx)
                    {
                        _logger.LogWarning(cleanupEx, "Failed to clean up uncommitted blob for EventId={EventId}, VideoId={VideoId}", eventId, videoId);
                    }
                }

                SafeDeleteDirectory(tempDir);
            }
        }

        private async Task<YtDlpDownloadResult> DownloadAudioAsMp3Async(string videoId, string tempDir, CancellationToken requestCt)
        {
            string ytDlpExecutable = ResolveYtDlpExecutable();
            string? ffmpegLocation = ResolveFfmpegLocation();
            if (OperatingSystem.IsLinux())
            {
                // Flex Consumption: wwwroot is a read-only package mount without +x -> stage to writable /tmp.
                ytDlpExecutable = StageLinuxTool(ytDlpExecutable);
                if (!string.IsNullOrWhiteSpace(ffmpegLocation))
                {
                    string stagedFfmpeg = StageLinuxTool(Path.Combine(ffmpegLocation, "ffmpeg"));
                    string ffprobeSrc = Path.Combine(ffmpegLocation, "ffprobe");
                    if (File.Exists(ffprobeSrc))
                    {
                        StageLinuxTool(ffprobeSrc);
                    }
                    ffmpegLocation = Path.GetDirectoryName(stagedFfmpeg) ?? ffmpegLocation;
                }
            }
            else
            {
                EnsureBundledToolExecutable(ytDlpExecutable);
            }
            string outputTemplate = Path.Combine(tempDir, "audio.%(ext)s");
            string watchUrl = $"https://www.youtube.com/watch?v={videoId}";

            var psi = new ProcessStartInfo
            {
                FileName = ytDlpExecutable,
                WorkingDirectory = tempDir,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };

            psi.ArgumentList.Add("--no-playlist");
            psi.ArgumentList.Add("--no-warnings");
            psi.ArgumentList.Add("--no-progress");
            psi.ArgumentList.Add("--extract-audio");
            psi.ArgumentList.Add("--audio-format");
            psi.ArgumentList.Add("mp3");
            psi.ArgumentList.Add("--audio-quality");
            psi.ArgumentList.Add(_ytDlpAudioQuality);
            psi.ArgumentList.Add("--max-filesize");
            psi.ArgumentList.Add(YtDlpMaxDownloadFilesize);
            psi.ArgumentList.Add("--socket-timeout");
            psi.ArgumentList.Add("15");

            if (!string.IsNullOrWhiteSpace(ffmpegLocation))
            {
                psi.ArgumentList.Add("--ffmpeg-location");
                psi.ArgumentList.Add(ffmpegLocation);
            }

            if (!string.IsNullOrWhiteSpace(_configuredYtDlpCookiesPath) && File.Exists(_configuredYtDlpCookiesPath))
            {
                psi.ArgumentList.Add("--cookies");
                psi.ArgumentList.Add(_configuredYtDlpCookiesPath);
            }

            psi.ArgumentList.Add("-o");
            psi.ArgumentList.Add(outputTemplate);
            psi.ArgumentList.Add("--");
            psi.ArgumentList.Add(watchUrl);

            using var process = new Process { StartInfo = psi };

            try
            {
                if (!process.Start())
                {
                    _logger.LogError("Failed to start yt-dlp process for VideoId={VideoId}.", videoId);
                    return new YtDlpDownloadResult(false, HttpStatusCode.ServiceUnavailable, "A YouTube hangletöltő (yt-dlp) indítása sikertelen.", null, 0);
                }
            }
            catch (Win32Exception ex)
            {
                _logger.LogError(ex, "yt-dlp binary could not be launched (path={Executable}) for VideoId={VideoId}.", ytDlpExecutable, videoId);
                return new YtDlpDownloadResult(
                    false,
                    HttpStatusCode.ServiceUnavailable,
                    "A YouTube hangletöltő (yt-dlp) nem elérhető ezen a szerveren.",
                    null,
                    0);
            }

            Task<string> stdOutTask = process.StandardOutput.ReadToEndAsync();
            Task<string> stdErrTask = process.StandardError.ReadToEndAsync();

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(requestCt);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(_ytDlpTimeoutSeconds));

            try
            {
                await process.WaitForExitAsync(timeoutCts.Token);
            }
            catch (OperationCanceledException) when (!requestCt.IsCancellationRequested)
            {
                TryKillProcessTree(process);
                _logger.LogWarning("yt-dlp timed out after {TimeoutSeconds}s for VideoId={VideoId}.", _ytDlpTimeoutSeconds, videoId);
                return new YtDlpDownloadResult(
                    false,
                    HttpStatusCode.GatewayTimeout,
                    "A YouTube hangfájl letöltése időtúllépés miatt megszakadt.",
                    null,
                    0);
            }
            catch (OperationCanceledException)
            {
                TryKillProcessTree(process);
                throw;
            }

            string stdOut = string.Empty;
            string stdErr = string.Empty;
            try
            {
                stdOut = await stdOutTask;
                stdErr = await stdErrTask;
            }
            catch
            {
                // Ignore stream read errors after exit
            }

            if (process.ExitCode != 0)
            {
                string combinedSnippet = SanitizeProcessOutput(string.IsNullOrWhiteSpace(stdErr) ? stdOut : stdErr);
                _logger.LogWarning(
                    "yt-dlp exited with code {ExitCode} for VideoId={VideoId}. Output: {OutputSnippet}",
                    process.ExitCode,
                    videoId,
                    combinedSnippet);

                if (combinedSnippet.Contains("max-filesize", StringComparison.OrdinalIgnoreCase) ||
                    combinedSnippet.Contains("larger than max", StringComparison.OrdinalIgnoreCase))
                {
                    return new YtDlpDownloadResult(
                        false,
                        HttpStatusCode.BadRequest,
                        "A hangfájl túl nagy (max 20 MB).",
                        null,
                        0);
                }

                if (combinedSnippet.Contains("ffmpeg", StringComparison.OrdinalIgnoreCase) ||
                    combinedSnippet.Contains("ffprobe", StringComparison.OrdinalIgnoreCase))
                {
                    return new YtDlpDownloadResult(
                        false,
                        HttpStatusCode.ServiceUnavailable,
                        "A szerveren hiányzik az MP3 konvertáló (ffmpeg) összetevő.",
                        null,
                        0);
                }

                return new YtDlpDownloadResult(
                    false,
                    HttpStatusCode.BadGateway,
                    "A YouTube hangfájl letöltése vagy MP3 konvertálása sikertelen.",
                    null,
                    0);
            }

            string? mp3Path = Directory.EnumerateFiles(tempDir, "*.mp3", SearchOption.TopDirectoryOnly).FirstOrDefault();
            if (string.IsNullOrWhiteSpace(mp3Path) || !File.Exists(mp3Path))
            {
                string snippet = SanitizeProcessOutput(string.IsNullOrWhiteSpace(stdErr) ? stdOut : stdErr);
                _logger.LogWarning(
                    "yt-dlp succeeded (exit 0) but produced no .mp3 file for VideoId={VideoId}. Output: {OutputSnippet}",
                    videoId,
                    snippet);

                if (snippet.Contains("max-filesize", StringComparison.OrdinalIgnoreCase) ||
                    snippet.Contains("larger than max", StringComparison.OrdinalIgnoreCase))
                {
                    return new YtDlpDownloadResult(
                        false,
                        HttpStatusCode.BadRequest,
                        "A hangfájl túl nagy (max 20 MB).",
                        null,
                        0);
                }

                return new YtDlpDownloadResult(
                    false,
                    HttpStatusCode.BadGateway,
                    "A letöltött YouTube hangfájl nem konvertálható MP3 formátumba.",
                    null,
                    0);
            }

            var fileInfo = new FileInfo(mp3Path);
            if (fileInfo.Length <= 0)
            {
                return new YtDlpDownloadResult(false, HttpStatusCode.BadGateway, "A letöltött MP3 hangfájl üres.", null, 0);
            }

            if (fileInfo.Length > AfterpartyMediaEndpoints.MaxAudioSizeBytes)
            {
                _logger.LogWarning(
                    "Converted MP3 exceeded 20MB limit for VideoId={VideoId} ({SizeBytes} bytes).",
                    videoId,
                    fileInfo.Length);
                return new YtDlpDownloadResult(
                    false,
                    HttpStatusCode.BadRequest,
                    "A hangfájl túl nagy (max 20 MB).",
                    null,
                    fileInfo.Length);
            }

            return new YtDlpDownloadResult(true, HttpStatusCode.OK, null, mp3Path, fileInfo.Length);
        }

        private string ResolveYtDlpExecutable()
        {
            if (!string.IsNullOrWhiteSpace(_configuredYtDlpPath))
            {
                return _configuredYtDlpPath;
            }

            string baseDir = AppContext.BaseDirectory;
            string[] candidates = OperatingSystem.IsWindows()
                ? new[]
                {
                    Path.Combine(baseDir, "tools", "yt-dlp.exe"),
                    Path.Combine(baseDir, "yt-dlp.exe"),
                    Path.Combine(baseDir, "tools", "yt-dlp"),
                    Path.Combine(baseDir, "yt-dlp")
                }
                : new[]
                {
                    Path.Combine(baseDir, "tools", "yt-dlp"),
                    Path.Combine(baseDir, "tools", "yt-dlp_linux"),
                    Path.Combine(baseDir, "yt-dlp"),
                    Path.Combine(baseDir, "yt-dlp_linux")
                };

            foreach (string candidate in candidates)
            {
                if (File.Exists(candidate))
                {
                    return candidate;
                }
            }

            return OperatingSystem.IsWindows() ? "yt-dlp.exe" : "yt-dlp";
        }

        /// <summary>
        /// Zip deploy on Linux (incl. Flex Consumption) often drops the executable bit on bundled tools/.
        /// </summary>
        private static void EnsureBundledToolExecutable(string path)
        {
            if (!OperatingSystem.IsLinux() || string.IsNullOrWhiteSpace(path) || !File.Exists(path))
            {
                return;
            }

            if (!path.Contains("/tools/", StringComparison.Ordinal) && !path.Contains("\\tools\\", StringComparison.Ordinal))
            {
                return;
            }

            try
            {
                var chmodPsi = new ProcessStartInfo
                {
                    FileName = "/bin/chmod",
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    UseShellExecute = false,
                    CreateNoWindow = true
                };
                chmodPsi.ArgumentList.Add("+x");
                chmodPsi.ArgumentList.Add(path);
                using var chmod = Process.Start(chmodPsi);
                chmod?.WaitForExit(5000);
            }
            catch
            {
                // best effort; Process.Start on yt-dlp may still fail with a clear 503
            }
        }

        private static readonly object StageToolsLock = new();

        /// <summary>
        /// Copies a bundled Linux tool to a writable temp dir and sets the executable bit.
        /// Returns the staged path, or the original path if staging is not possible.
        /// </summary>
        private string StageLinuxTool(string sourcePath)
        {
            if (!OperatingSystem.IsLinux() || string.IsNullOrWhiteSpace(sourcePath) || !File.Exists(sourcePath))
            {
                return sourcePath;
            }

            try
            {
                string stageDir = Path.Combine(Path.GetTempPath(), "ej-ap-tools");
                string destPath = Path.Combine(stageDir, Path.GetFileName(sourcePath));
                lock (StageToolsLock)
                {
                    Directory.CreateDirectory(stageDir);
                    var srcInfo = new FileInfo(sourcePath);
                    var dstInfo = new FileInfo(destPath);
                    if (!dstInfo.Exists || dstInfo.Length != srcInfo.Length)
                    {
                        string tmp = destPath + "." + Guid.NewGuid().ToString("N");
                        File.Copy(sourcePath, tmp, overwrite: true);
                        File.Move(tmp, destPath, overwrite: true);
                    }

                    File.SetUnixFileMode(
                        destPath,
                        UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute |
                        UnixFileMode.GroupRead | UnixFileMode.GroupExecute |
                        UnixFileMode.OtherRead | UnixFileMode.OtherExecute);
                }

                return destPath;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Could not stage tool {Source} to temp dir; falling back to in-place path.", sourcePath);
                EnsureBundledToolExecutable(sourcePath);
                return sourcePath;
            }
        }

        private string? ResolveFfmpegLocation()
        {
            if (!string.IsNullOrWhiteSpace(_configuredFfmpegLocation))
            {
                return _configuredFfmpegLocation;
            }

            string baseDir = AppContext.BaseDirectory;
            string fileName = OperatingSystem.IsWindows() ? "ffmpeg.exe" : "ffmpeg";

            string toolsPath = Path.Combine(baseDir, "tools", fileName);
            if (File.Exists(toolsPath))
            {
                return Path.Combine(baseDir, "tools");
            }

            string rootPath = Path.Combine(baseDir, fileName);
            if (File.Exists(rootPath))
            {
                return baseDir;
            }

            return null;
        }

        private static string SanitizeProcessOutput(string? output)
        {
            if (string.IsNullOrWhiteSpace(output))
            {
                return string.Empty;
            }

            string trimmed = output.Trim().Replace("\r", " ").Replace("\n", " ");
            return trimmed.Length > 500 ? trimmed.Substring(0, 500) : trimmed;
        }

        private static void TryKillProcessTree(Process process)
        {
            try
            {
                if (!process.HasExited)
                {
                    process.Kill(entireProcessTree: true);
                }
            }
            catch
            {
                // Best effort process cleanup
            }
        }

        private void SafeDeleteDirectory(string? dirPath)
        {
            if (string.IsNullOrWhiteSpace(dirPath) || !Directory.Exists(dirPath))
            {
                return;
            }

            try
            {
                Directory.Delete(dirPath, recursive: true);
            }
            catch (Exception ex)
            {
                _logger.LogWarning(ex, "Failed to delete temporary YouTube import directory.");
            }
        }

        private static async Task<long?> GetOpenSessionIdAsync(SqlConnection conn, long eventId, CancellationToken ct)
        {
            const string sql = @"
                SELECT TOP 1 s.Id
                FROM [AP].[AfterpartySessions] s
                WHERE s.EventId = @EventID
                  AND s.Status IN (N'Draft', N'Active', N'Paused')
                ORDER BY s.Id DESC;";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@EventID", eventId);

            object? scalar = await cmd.ExecuteScalarAsync(ct);
            return scalar != null && scalar != DBNull.Value ? Convert.ToInt64(scalar) : null;
        }

        private static async Task<string?> GetWishStatusAsync(SqlConnection conn, long sessionId, long wishId, CancellationToken ct)
        {
            const string sql = @"
                SELECT TOP 1 w.Status
                FROM [AP].[Wishes] w
                WHERE w.Id = @WishId
                  AND w.SessionId = @SessionId;";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@WishId", wishId);
            cmd.Parameters.AddWithValue("@SessionId", sessionId);

            object? scalar = await cmd.ExecuteScalarAsync(ct);
            return scalar != null && scalar != DBNull.Value ? scalar.ToString()?.Trim() : null;
        }

        private async Task<SpChangeResult> ExecuteSpChangeAfterpartyAsync(
            SqlConnection conn,
            long eventId,
            CallerIdentity identity,
            string action,
            string requestJson,
            string? parsedYouTubeVideoId,
            CancellationToken ct)
        {
            int returnValue = -1;
            string returnDescription = "Ismeretlen hiba.";
            string? resultJson = null;
            var outbox = new List<(string TargetGroup, string EventName, string PayloadJson)>();

            using var cmd = new SqlCommand("[AP].[spChangeAfterparty]", conn);
            cmd.CommandType = CommandType.StoredProcedure;
            cmd.Parameters.AddWithValue("@EventID", eventId);
            cmd.Parameters.AddWithValue("@UserID", identity.UserId!.Value);
            cmd.Parameters.AddWithValue("@DeviceKey", !string.IsNullOrEmpty(identity.DeviceKey) ? (object)identity.DeviceKey : DBNull.Value);
            cmd.Parameters.AddWithValue("@Action", action);
            cmd.Parameters.AddWithValue("@Json", requestJson);
            cmd.Parameters.AddWithValue("@ParsedSourceType", DBNull.Value);
            cmd.Parameters.AddWithValue("@ParsedSpotifyTrackId", DBNull.Value);
            cmd.Parameters.AddWithValue("@ParsedYouTubeVideoId", !string.IsNullOrWhiteSpace(parsedYouTubeVideoId) ? (object)parsedYouTubeVideoId : DBNull.Value);
            cmd.Parameters.AddWithValue("@AllowedBlobBaseUrl", !string.IsNullOrWhiteSpace(_allowedApMediaBlobBaseUrl) ? (object)_allowedApMediaBlobBaseUrl : DBNull.Value);
            cmd.Parameters.AddWithValue("@IsSysadmin", identity.IsSysadmin ? 1 : 0);

            using var reader = await cmd.ExecuteReaderAsync(ct);
            if (await reader.ReadAsync(ct))
            {
                returnValue = Convert.ToInt32(reader["ReturnValue"]);
                returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                resultJson = reader["ResultJson"] == DBNull.Value ? null : reader["ResultJson"]?.ToString();
            }

            if (returnValue == 1 && await reader.NextResultAsync(ct))
            {
                while (await reader.ReadAsync(ct))
                {
                    var targetGroup = reader["TargetGroup"]?.ToString();
                    var eventName = reader["EventName"]?.ToString();
                    var payloadJson = reader["PayloadJson"]?.ToString();

                    if (!string.IsNullOrEmpty(targetGroup) &&
                        !string.IsNullOrEmpty(eventName) &&
                        !string.IsNullOrEmpty(payloadJson))
                    {
                        outbox.Add((targetGroup, eventName, payloadJson));
                    }
                }
            }

            return new SpChangeResult(returnValue, returnDescription, resultJson, outbox);
        }

        private static long? ExtractTrackIdFromCreateResult(string? resultJson)
        {
            if (string.IsNullOrWhiteSpace(resultJson))
            {
                return null;
            }

            try
            {
                using var doc = JsonDocument.Parse(resultJson);
                if (TryGetPropertyIgnoreCase(doc.RootElement, "Track", out var trackElem) &&
                    TryGetPropertyIgnoreCase(trackElem, "Id", out var idElem) &&
                    idElem.ValueKind == JsonValueKind.Number &&
                    idElem.TryGetInt64(out long trackId))
                {
                    return trackId;
                }
            }
            catch (JsonException)
            {
                // Ignore parse error
            }

            return null;
        }

        private static (long? SessionId, long? StateVersion, long? SetlistItemId, int? SortOrder) ExtractSetlistIds(string? resultJson)
        {
            if (string.IsNullOrWhiteSpace(resultJson))
            {
                return (null, null, null, null);
            }

            try
            {
                using var doc = JsonDocument.Parse(resultJson);
                long? sessionId = TryGetPropertyIgnoreCase(doc.RootElement, "SessionId", out var sElem) && sElem.ValueKind == JsonValueKind.Number && sElem.TryGetInt64(out long sVal) ? sVal : null;
                long? stateVersion = TryGetPropertyIgnoreCase(doc.RootElement, "StateVersion", out var vElem) && vElem.ValueKind == JsonValueKind.Number && vElem.TryGetInt64(out long vVal) ? vVal : null;
                long? setlistItemId = TryGetPropertyIgnoreCase(doc.RootElement, "SetlistItemId", out var iElem) && iElem.ValueKind == JsonValueKind.Number && iElem.TryGetInt64(out long iVal) ? iVal : null;
                int? sortOrder = TryGetPropertyIgnoreCase(doc.RootElement, "SortOrder", out var oElem) && oElem.ValueKind == JsonValueKind.Number && oElem.TryGetInt32(out int oVal) ? oVal : null;
                return (sessionId, stateVersion, setlistItemId, sortOrder);
            }
            catch (JsonException)
            {
                return (null, null, null, null);
            }
        }

        private async Task PublishSignalROutboxAsync(
            long eventId,
            string action,
            List<(string TargetGroup, string EventName, string PayloadJson)> rawOutbox,
            CancellationToken ct)
        {
            if (rawOutbox.Count == 0)
            {
                return;
            }

            if (_serviceBusClient == null)
            {
                _logger.LogWarning("ServiceBusClient is not configured. Afterparty real-time updates will not be sent for Action={Action}.", action);
                return;
            }

            var messages = new List<ServiceBusMessage>(rawOutbox.Count);
            foreach (var (targetGroup, eventName, payloadJson) in rawOutbox)
            {
                string finalPayloadJson = payloadJson;
                if (string.Equals(eventName, "Ap.Setlist", StringComparison.OrdinalIgnoreCase) &&
                    !targetGroup.EndsWith("_gamemaster", StringComparison.OrdinalIgnoreCase))
                {
                    finalPayloadJson = AfterpartyEndpoints.StripLocalFilePathForNonDj(payloadJson);
                }

                var sbPayload = new
                {
                    TargetGroup = targetGroup,
                    EventName = eventName,
                    PayloadJson = JsonSerializer.Deserialize<object>(finalPayloadJson)
                };

                var sbMessage = new ServiceBusMessage(JsonSerializer.Serialize(sbPayload, JsonOpts))
                {
                    MessageId = Guid.NewGuid().ToString()
                };
                sbMessage.ApplicationProperties["channel"] = "signalr";
                messages.Add(sbMessage);
            }

            await using var sender = _serviceBusClient.CreateSender(
                Environment.GetEnvironmentVariable("CommunicationTopic") ?? "communication");
            await sender.SendMessagesAsync(messages, ct);
            _logger.LogInformation(
                "Published {Count} Afterparty SignalR messages for EventID={EventId}, Action={Action}.",
                messages.Count,
                eventId,
                action);
        }
    }
}
