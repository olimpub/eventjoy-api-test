using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Claims;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace EventJoy.Api
{
    public sealed record MusicSearchTrackItem(
        string Artist,
        string Title,
        int? DurationSeconds,
        string? CoverUrl,
        string ExternalId);

    public sealed record MusicSearchUpstreamResult(
        bool Success,
        bool FromCache,
        List<MusicSearchTrackItem> Items);

    /// <summary>
    /// Stateless Deezer metadata search proxy (not business logic):
    /// - Dedicated HttpClient (~4s timeout, no retry)
    /// - 24h in-memory success cache on normalized query
    /// - 60s in-memory error cache when Deezer is unavailable
    /// - Variant suffix collapsing (Remix/Live/Remastered/Radio Edit/Karaoke/Cover/Instrumental)
    /// - Per-device sliding-window rate limiter (default 12 / 10 min, configurable via app settings)
    /// </summary>
    public sealed class AfterpartyMusicSearchService
    {
        private const int DefaultCacheHours = 24;
        private const int DefaultErrorCacheSeconds = 60;
        private const int DefaultRateLimitCount = 12;
        private const int DefaultRateLimitWindowMinutes = 10;
        private const int MaxCacheEntries = 4096;
        private const int DeezerFetchLimit = 40;
        private static readonly TimeSpan DeezerHttpTimeout = TimeSpan.FromSeconds(4);

        private static readonly Regex VariantParenSuffixRegex = new(
            @"\s*[\(\[][^\)\]]*\b(?:remix|live|remaster(?:ed)?|radio\s+edit|karaoke|cover|instrumental)\b[^\)\]]*[\)\]]\s*$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex VariantDashSuffixRegex = new(
            @"\s+[-–—]\s+[^\(\[]*\b(?:remix|live|remaster(?:ed)?|radio\s+edit|karaoke|cover|instrumental)\b.*$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private sealed record CacheEntry(
            bool IsError,
            List<MusicSearchTrackItem> Items,
            DateTimeOffset ExpiresAtUtc);

        private sealed class RateLimitBucket
        {
            public object SyncRoot { get; } = new();
            public Queue<DateTimeOffset> Timestamps { get; } = new();
        }

        private readonly ILogger<AfterpartyMusicSearchService> _logger;
        private readonly HttpClient _httpClient;
        private readonly TimeSpan _successCacheTtl;
        private readonly TimeSpan _errorCacheTtl;
        private readonly ConcurrentDictionary<string, CacheEntry> _cache = new(StringComparer.Ordinal);
        private readonly ConcurrentDictionary<string, RateLimitBucket> _rateLimits = new(StringComparer.Ordinal);

        public int RateLimitCount { get; }
        public int RateLimitWindowMinutes { get; }

        public AfterpartyMusicSearchService(
            ILogger<AfterpartyMusicSearchService> logger,
            IConfiguration? configuration = null)
        {
            _logger = logger;

            _httpClient = new HttpClient
            {
                Timeout = DeezerHttpTimeout
            };
            _httpClient.DefaultRequestHeaders.TryAddWithoutValidation("Accept", "application/json");
            _httpClient.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "EventJoy-Afterparty/1.0");

            string? rawCacheHrs = ReadConfigValue(configuration, "ApMusicSearchCacheHours");
            int cacheHours = int.TryParse(rawCacheHrs, out int parsedHrs) && parsedHrs > 0
                ? parsedHrs
                : DefaultCacheHours;
            _successCacheTtl = TimeSpan.FromHours(cacheHours);

            string? rawErrSec = ReadConfigValue(configuration, "ApMusicSearchErrorCacheSeconds");
            int errSec = int.TryParse(rawErrSec, out int parsedErrSec) && parsedErrSec > 0
                ? parsedErrSec
                : DefaultErrorCacheSeconds;
            _errorCacheTtl = TimeSpan.FromSeconds(errSec);

            string? rawRateCount = ReadConfigValue(configuration, "ApMusicSearchRateLimitCount");
            RateLimitCount = int.TryParse(rawRateCount, out int parsedRateCount) && parsedRateCount > 0
                ? parsedRateCount
                : DefaultRateLimitCount;

            string? rawRateWin = ReadConfigValue(configuration, "ApMusicSearchRateLimitWindowMinutes");
            RateLimitWindowMinutes = int.TryParse(rawRateWin, out int parsedRateWin) && parsedRateWin > 0
                ? parsedRateWin
                : DefaultRateLimitWindowMinutes;
        }

        private static string? ReadConfigValue(IConfiguration? configuration, string key)
        {
            string? value = configuration?[key];
            if (string.IsNullOrWhiteSpace(value))
            {
                value = Environment.GetEnvironmentVariable(key);
            }

            return string.IsNullOrWhiteSpace(value) ? null : value.Trim();
        }

        public (bool Allowed, int RetryAfterSeconds) CheckAndRecordRateLimit(long eventId, string actorKey)
        {
            DateTimeOffset now = DateTimeOffset.UtcNow;
            TimeSpan window = TimeSpan.FromMinutes(RateLimitWindowMinutes);
            DateTimeOffset cutoff = now - window;
            string bucketKey = $"{eventId}|{actorKey}";

            var bucket = _rateLimits.GetOrAdd(bucketKey, _ => new RateLimitBucket());
            lock (bucket.SyncRoot)
            {
                while (bucket.Timestamps.Count > 0 && bucket.Timestamps.Peek() < cutoff)
                {
                    bucket.Timestamps.Dequeue();
                }

                if (bucket.Timestamps.Count >= RateLimitCount)
                {
                    DateTimeOffset oldest = bucket.Timestamps.Peek();
                    int retrySec = (int)Math.Ceiling((oldest + window - now).TotalSeconds);
                    if (retrySec < 1) retrySec = 1;
                    return (false, retrySec);
                }

                bucket.Timestamps.Enqueue(now);
            }

            if (_rateLimits.Count > 4096)
            {
                CleanupStaleRateLimitBuckets(cutoff);
            }

            return (true, 0);
        }

        private void CleanupStaleRateLimitBuckets(DateTimeOffset cutoff)
        {
            foreach (var kvp in _rateLimits)
            {
                bool empty = false;
                lock (kvp.Value.SyncRoot)
                {
                    while (kvp.Value.Timestamps.Count > 0 && kvp.Value.Timestamps.Peek() < cutoff)
                    {
                        kvp.Value.Timestamps.Dequeue();
                    }
                    empty = kvp.Value.Timestamps.Count == 0;
                }

                if (empty)
                {
                    _rateLimits.TryRemove(kvp.Key, out _);
                }
            }
        }

        public async Task<MusicSearchUpstreamResult> SearchAsync(string rawQuery, int limit, CancellationToken ct)
        {
            string normalizedKey = AfterpartyTrackNormalizer.NormalizeSearchQuery(rawQuery);
            DateTimeOffset now = DateTimeOffset.UtcNow;

            if (!string.IsNullOrEmpty(normalizedKey) && _cache.TryGetValue(normalizedKey, out var cached))
            {
                if (cached.ExpiresAtUtc > now)
                {
                    if (cached.IsError)
                    {
                        return new MusicSearchUpstreamResult(false, true, new List<MusicSearchTrackItem>());
                    }

                    return new MusicSearchUpstreamResult(true, true, cached.Items.Take(limit).ToList());
                }

                _cache.TryRemove(normalizedKey, out _);
            }

            string requestUrl = $"https://api.deezer.com/search/track?q={Uri.EscapeDataString(rawQuery)}&limit={DeezerFetchLimit}";

            try
            {
                using var response = await _httpClient.GetAsync(requestUrl, HttpCompletionOption.ResponseHeadersRead, ct);
                if (!response.IsSuccessStatusCode)
                {
                    _logger.LogWarning("Deezer search returned HTTP {StatusCode} for query '{Query}'", (int)response.StatusCode, normalizedKey);
                    CacheFailure(normalizedKey, now);
                    return new MusicSearchUpstreamResult(false, false, new List<MusicSearchTrackItem>());
                }

                string body = await response.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind != JsonValueKind.Object)
                {
                    CacheFailure(normalizedKey, now);
                    return new MusicSearchUpstreamResult(false, false, new List<MusicSearchTrackItem>());
                }

                if (doc.RootElement.TryGetProperty("error", out var errElem) &&
                    errElem.ValueKind != JsonValueKind.Null &&
                    errElem.ValueKind != JsonValueKind.Undefined)
                {
                    _logger.LogWarning("Deezer search returned API error payload for query '{Query}': {Error}", normalizedKey, errElem.ToString());
                    CacheFailure(normalizedKey, now);
                    return new MusicSearchUpstreamResult(false, false, new List<MusicSearchTrackItem>());
                }

                var rawTracks = new List<MusicSearchTrackItem>();
                if (doc.RootElement.TryGetProperty("data", out var dataElem) && dataElem.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in dataElem.EnumerateArray())
                    {
                        if (item.ValueKind != JsonValueKind.Object) continue;

                        long? id = TryReadInt64(item, "id");
                        string? title = TryReadString(item, "title");
                        if (!id.HasValue || id.Value <= 0 || string.IsNullOrWhiteSpace(title))
                        {
                            continue;
                        }

                        string artist = string.Empty;
                        if (item.TryGetProperty("artist", out var artistElem) && artistElem.ValueKind == JsonValueKind.Object)
                        {
                            artist = TryReadString(artistElem, "name") ?? string.Empty;
                        }

                        int? durationSec = TryReadInt32(item, "duration");
                        if (durationSec.HasValue && durationSec.Value <= 0)
                        {
                            durationSec = null;
                        }

                        string? coverUrl = null;
                        if (item.TryGetProperty("album", out var albumElem) && albumElem.ValueKind == JsonValueKind.Object)
                        {
                            coverUrl = ValidateHttpsUrl(TryReadString(albumElem, "cover_medium"));
                        }

                        rawTracks.Add(new MusicSearchTrackItem(
                            Artist: artist.Trim(),
                            Title: title.Trim(),
                            DurationSeconds: durationSec,
                            CoverUrl: coverUrl,
                            ExternalId: $"deezer:{id.Value}"));
                    }
                }

                List<MusicSearchTrackItem> deduplicated = DeduplicateVariants(rawTracks);
                CacheSuccess(normalizedKey, deduplicated, now);

                return new MusicSearchUpstreamResult(true, false, deduplicated.Take(limit).ToList());
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                throw;
            }
            catch (Exception ex)
            {
                _logger.LogWarning(ex, "Deezer search failed for query '{Query}'", normalizedKey);
                CacheFailure(normalizedKey, now);
                return new MusicSearchUpstreamResult(false, false, new List<MusicSearchTrackItem>());
            }
        }

        private void CacheSuccess(string key, List<MusicSearchTrackItem> items, DateTimeOffset now)
        {
            if (string.IsNullOrEmpty(key)) return;
            EnsureCacheCapacity(now);
            _cache[key] = new CacheEntry(false, items, now + _successCacheTtl);
        }

        private void CacheFailure(string key, DateTimeOffset now)
        {
            if (string.IsNullOrEmpty(key)) return;
            EnsureCacheCapacity(now);
            _cache[key] = new CacheEntry(true, new List<MusicSearchTrackItem>(), now + _errorCacheTtl);
        }

        private void EnsureCacheCapacity(DateTimeOffset now)
        {
            if (_cache.Count < MaxCacheEntries) return;

            foreach (var kvp in _cache)
            {
                if (kvp.Value.ExpiresAtUtc <= now)
                {
                    _cache.TryRemove(kvp.Key, out _);
                }
            }

            if (_cache.Count >= MaxCacheEntries)
            {
                foreach (var key in _cache.Keys.Take(_cache.Count / 4))
                {
                    _cache.TryRemove(key, out _);
                }
            }
        }

        internal static string? ValidateHttpsUrl(string? rawUrl)
        {
            if (string.IsNullOrWhiteSpace(rawUrl))
            {
                return null;
            }

            string trimmed = rawUrl.Trim();
            if (Uri.TryCreate(trimmed, UriKind.Absolute, out var uri) &&
                string.Equals(uri.Scheme, "https", StringComparison.OrdinalIgnoreCase))
            {
                return uri.AbsoluteUri;
            }

            return null;
        }

        internal static (string BaseTitle, bool HasVariantSuffix) StripVariantSuffixes(string title)
        {
            if (string.IsNullOrWhiteSpace(title))
            {
                return (string.Empty, false);
            }

            string current = title.Trim();
            bool strippedAny = false;

            for (int i = 0; i < 4; i++)
            {
                string next = VariantParenSuffixRegex.Replace(current, string.Empty).Trim();
                if (string.Equals(next, current, StringComparison.Ordinal))
                {
                    next = VariantDashSuffixRegex.Replace(current, string.Empty).Trim();
                }

                if (string.IsNullOrWhiteSpace(next) || string.Equals(next, current, StringComparison.Ordinal))
                {
                    break;
                }

                current = next;
                strippedAny = true;
            }

            return (current, strippedAny);
        }

        internal static List<MusicSearchTrackItem> DeduplicateVariants(List<MusicSearchTrackItem> items)
        {
            if (items.Count <= 1)
            {
                return items;
            }

            var groups = new Dictionary<string, (int FirstIndex, MusicSearchTrackItem Winner, bool WinnerHasSuffix)>(StringComparer.Ordinal);
            var seenExternalIds = new HashSet<string>(StringComparer.Ordinal);

            for (int i = 0; i < items.Count; i++)
            {
                var item = items[i];
                if (!seenExternalIds.Add(item.ExternalId))
                {
                    continue;
                }

                var (baseTitle, hasSuffix) = StripVariantSuffixes(item.Title);
                string groupKey = AfterpartyTrackNormalizer.NormalizeTrackKey(item.Artist, baseTitle);
                if (string.IsNullOrEmpty(groupKey))
                {
                    groupKey = item.ExternalId;
                }

                if (!groups.TryGetValue(groupKey, out var existing))
                {
                    groups[groupKey] = (i, item, hasSuffix);
                }
                else
                {
                    bool replace = false;
                    if (existing.WinnerHasSuffix && !hasSuffix)
                    {
                        replace = true;
                    }
                    else if (existing.WinnerHasSuffix == hasSuffix && item.Title.Length < existing.Winner.Title.Length)
                    {
                        replace = true;
                    }

                    if (replace)
                    {
                        groups[groupKey] = (existing.FirstIndex, item, hasSuffix);
                    }
                }
            }

            return groups.Values
                .OrderBy(g => g.FirstIndex)
                .Select(g => g.Winner)
                .ToList();
        }

        private static string? TryReadString(JsonElement obj, string propName)
        {
            if (obj.TryGetProperty(propName, out var elem) && elem.ValueKind == JsonValueKind.String)
            {
                string? val = elem.GetString()?.Trim();
                return string.IsNullOrWhiteSpace(val) ? null : val;
            }
            return null;
        }

        private static long? TryReadInt64(JsonElement obj, string propName)
        {
            if (obj.TryGetProperty(propName, out var elem))
            {
                if (elem.ValueKind == JsonValueKind.Number && elem.TryGetInt64(out long val))
                {
                    return val;
                }
                if (elem.ValueKind == JsonValueKind.String && long.TryParse(elem.GetString()?.Trim(), out long strVal))
                {
                    return strVal;
                }
            }
            return null;
        }

        private static int? TryReadInt32(JsonElement obj, string propName)
        {
            if (obj.TryGetProperty(propName, out var elem))
            {
                if (elem.ValueKind == JsonValueKind.Number && elem.TryGetInt32(out int val))
                {
                    return val;
                }
                if (elem.ValueKind == JsonValueKind.String && int.TryParse(elem.GetString()?.Trim(), out int strVal))
                {
                    return strVal;
                }
            }
            return null;
        }
    }

    /// <summary>
    /// Afterparty music search proxy (Deezer) for guests and logged-in event members:
    /// - GET /api/ap/music/search?eventId=&amp;q=&amp;limit=
    /// </summary>
    public class AfterpartyMusicSearchEndpoints
    {
        private const int MinQueryLength = 2;
        private const int MaxQueryLength = 100;
        private const int DefaultLimit = 10;
        private const int MaxLimit = 15;

        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };

        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly string _jwtSecret;
        private readonly AfterpartyMusicSearchService _musicSearchService;

        public AfterpartyMusicSearchEndpoints(ILoggerFactory loggerFactory, IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<AfterpartyMusicSearchEndpoints>();
            var configuration = serviceProvider.GetService<IConfiguration>();
            _connectionString = ReadConfigValue(configuration, "SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString app setting is missing.");
            _jwtSecret = ReadConfigValue(configuration, "JwtSecret")
                ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";
            _musicSearchService = serviceProvider.GetService<AfterpartyMusicSearchService>()
                ?? new AfterpartyMusicSearchService(loggerFactory.CreateLogger<AfterpartyMusicSearchService>(), configuration);
        }

        private sealed record CallerIdentity(
            int? UserId,
            string? DeviceKey,
            long? TokenEventId,
            bool IsSysadmin);

        private static string? ReadConfigValue(IConfiguration? configuration, string key)
        {
            string? value = configuration?[key];
            if (string.IsNullOrWhiteSpace(value))
            {
                value = Environment.GetEnvironmentVariable(key);
            }

            return string.IsNullOrWhiteSpace(value) ? null : value.Trim();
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
                        new { ReturnValue = returnValue, ReturnDescription = returnDescription }
                    },
                    Result2 = result2
                }
                : new
                {
                    ReturnValue = returnValue,
                    ReturnDescription = returnDescription,
                    Result1 = new[]
                    {
                        new { ReturnValue = returnValue, ReturnDescription = returnDescription }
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

        private static async Task<bool> EventExistsAsync(SqlConnection conn, long eventId, CancellationToken ct)
        {
            const string sql = "SELECT TOP 1 1 FROM [EJ].[tblEvent] WHERE id = @EventID AND ActiveFlg = 1;";
            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@EventID", eventId);
            var res = await cmd.ExecuteScalarAsync(ct);
            return res != null && res != DBNull.Value;
        }

        private static async Task<(bool IsMember, bool IsDj)> GetEventMembershipAsync(
            SqlConnection conn,
            int userId,
            long eventId,
            CancellationToken ct)
        {
            const string sql = @"
                SELECT
                    COUNT(eu.id) AS MemberCnt,
                    ISNULL(MAX(CASE
                        WHEN r.RoleTypeID IN (1, 2)
                          OR r.id = 7
                          OR LOWER(LTRIM(RTRIM(ISNULL(r.Code, N'')))) IN (
                              N'organizer', N'host', N'owner',
                              N'game_master', N'gamemaster', N'quizmaster', N'qm',
                              N'staff', N'contributor', N'dj'
                          )
                        THEN 1 ELSE 0 END), 0) AS IsDj
                FROM [EJ].[tblEventUser] eu
                LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                WHERE eu.EventID = @EventID
                  AND eu.UserID = @UserID
                  AND eu.ActiveFlg = 1;";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@UserID", userId);
            cmd.Parameters.AddWithValue("@EventID", eventId);

            using var reader = await cmd.ExecuteReaderAsync(ct);
            if (await reader.ReadAsync(ct))
            {
                bool isMember = Convert.ToInt32(reader.GetValue(0)) > 0;
                bool isDj = Convert.ToInt32(reader.GetValue(1)) > 0;
                return (isMember, isDj);
            }

            return (false, false);
        }

        [Function("SearchAfterpartyMusic")]
        public async Task<HttpResponseData> SearchAfterpartyMusic(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/music/search")] HttpRequestData req)
        {
            CancellationToken ct = req.FunctionContext.CancellationToken;
            var identity = ExtractJwtIdentity(req, _jwtSecret);
            AfterpartyGuestIdentity? guest = null;

            if (identity.UserId == null)
            {
                guest = await AfterpartyGuestAuth.TryAuthenticateGuestAsync(_connectionString, req, ct);
                if (guest == null)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt hitelesítési token!");
                }
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? eventIdRaw = queryDict["eventId"] ?? queryDict["eventID"];
            long eventId;
            if (string.IsNullOrWhiteSpace(eventIdRaw))
            {
                if (guest != null)
                {
                    eventId = guest.EventId;
                }
                else if (identity.TokenEventId.HasValue)
                {
                    eventId = identity.TokenEventId.Value;
                }
                else
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen vagy hiányzó eventId paraméter.");
                }
            }
            else if (!long.TryParse(eventIdRaw.Trim(), out eventId) || eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen vagy hiányzó eventId paraméter.");
            }

            if (guest != null && guest.EventId != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez a vendég-token másik eseményhez tartozik.");
            }

            if (guest == null && identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            string? searchQuery = AfterpartyTrackNormalizer.SanitizeInputText(queryDict["q"] ?? queryDict["query"]);
            if (string.IsNullOrWhiteSpace(searchQuery) || searchQuery.Length < MinQueryLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, $"A keresési kifejezés (q) legalább {MinQueryLength} karakter legyen.");
            }

            if (searchQuery.Length > MaxQueryLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, $"A keresési kifejezés (q) legfeljebb {MaxQueryLength} karakter lehet.");
            }

            int limit = DefaultLimit;
            string? limitRaw = queryDict["limit"];
            if (!string.IsNullOrWhiteSpace(limitRaw))
            {
                if (!int.TryParse(limitRaw.Trim(), out int parsedLimit) || parsedLimit <= 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen limit paraméter.");
                }
                limit = Math.Min(parsedLimit, MaxLimit);
            }

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync(ct);

                if (!await EventExistsAsync(conn, eventId, ct))
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.NotFound, -1, "Az esemény nem található.");
                }

                bool isDj = false;
                string? rateLimitActorKey = null;

                if (guest != null)
                {
                    isDj = false;
                    rateLimitActorKey = "guest:" + guest.DeviceKey;
                }
                else if (identity.IsSysadmin)
                {
                    isDj = true;
                }
                else
                {
                    var (isMember, memberIsDj) = await GetEventMembershipAsync(conn, identity.UserId!.Value, eventId, ct);
                    if (!isMember)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nem vagy résztvevője ennek az eseménynek.");
                    }

                    isDj = memberIsDj;
                    if (!isDj)
                    {
                        rateLimitActorKey = !string.IsNullOrWhiteSpace(identity.DeviceKey)
                            ? "device:" + identity.DeviceKey
                            : "user:" + identity.UserId.Value;
                    }
                }

                if (!isDj && !string.IsNullOrWhiteSpace(rateLimitActorKey))
                {
                    var (allowed, retryAfterSeconds) = _musicSearchService.CheckAndRecordRateLimit(eventId, rateLimitActorKey);
                    if (!allowed)
                    {
                        var limitResp = await WriteEnvelopeAsync(
                            req,
                            HttpStatusCode.TooManyRequests,
                            -1,
                            $"Túl sok zenei keresés rövid időn belül (max {_musicSearchService.RateLimitCount} / {_musicSearchService.RateLimitWindowMinutes} perc). Próbáld újra később!",
                            new
                            {
                                Code = "MusicSearchRateLimited",
                                RetryAfterSeconds = retryAfterSeconds,
                                Limit = _musicSearchService.RateLimitCount,
                                WindowMinutes = _musicSearchService.RateLimitWindowMinutes
                            },
                            "MusicSearchRateLimited");
                        limitResp.Headers.Add("Retry-After", retryAfterSeconds.ToString());
                        return limitResp;
                    }
                }

                var searchResult = await _musicSearchService.SearchAsync(searchQuery, limit, ct);
                if (!searchResult.Success)
                {
                    return await WriteEnvelopeAsync(
                        req,
                        HttpStatusCode.ServiceUnavailable,
                        -1,
                        "A zenei kereső jelenleg nem elérhető. Próbáld újra később, vagy add meg kézzel a szám címét!",
                        new { Code = "MusicSearchUnavailable" },
                        "MusicSearchUnavailable");
                }

                var listingSnapshot = await AfterpartyTrackNormalizer.LoadSessionListingSnapshotAsync(conn, eventId, ct);
                var enrichedItems = searchResult.Items.Select(item => new
                {
                    item.Artist,
                    item.Title,
                    item.DurationSeconds,
                    item.CoverUrl,
                    item.ExternalId,
                    AlreadyOn = listingSnapshot.ResolveAlreadyOn(
                        artist: item.Artist,
                        title: item.Title,
                        externalId: item.ExternalId)
                }).ToList();

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    EventId = eventId,
                    Query = searchQuery,
                    FromCache = searchResult.FromCache,
                    Items = enrichedItems
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "SearchAfterpartyMusic SQL error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.RequestTimeout, -1, "A kérés megszakadt.");
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "SearchAfterpartyMusic error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }
    }
}
