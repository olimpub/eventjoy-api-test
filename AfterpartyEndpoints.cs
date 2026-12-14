using System;
using System.Collections.Generic;
using System.Data;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Claims;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Azure.Messaging.ServiceBus;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace EventJoy.Api
{
    public class AfterpartyEndpoints
    {
        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };

        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly string _jwtSecret;
        private readonly ServiceBusClient? _serviceBusClient;
        private readonly string? _allowedApMediaBlobBaseUrl;
        private readonly AfterpartyYouTubeResolver _youTubeResolver;

        public AfterpartyEndpoints(ILoggerFactory loggerFactory, IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<AfterpartyEndpoints>();
            var configuration = serviceProvider.GetService<IConfiguration>();
            _connectionString = configuration?["SqlConnectionString"]
                ?? Environment.GetEnvironmentVariable("SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString app setting is missing.");
            _jwtSecret = configuration?["JwtSecret"]
                ?? Environment.GetEnvironmentVariable("JwtSecret")
                ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";
            _serviceBusClient = serviceProvider.GetService<ServiceBusClient>();

            string? apMediaBlobHost = configuration?["ApMediaBlobHost"]
                ?? Environment.GetEnvironmentVariable("ApMediaBlobHost");
            string? storageConnectionString = configuration?["AzureWebJobsStorage"]
                ?? Environment.GetEnvironmentVariable("AzureWebJobsStorage");
            _allowedApMediaBlobBaseUrl = AfterpartyMediaEndpoints.ResolveAllowedBlobBaseUrl(apMediaBlobHost, storageConnectionString);
            _youTubeResolver = serviceProvider.GetService<AfterpartyYouTubeResolver>()
                ?? new AfterpartyYouTubeResolver(loggerFactory.CreateLogger<AfterpartyYouTubeResolver>(), configuration);
        }

        private sealed record CallerIdentity(
            int? UserId,
            string? DeviceKey,
            long? TokenEventId,
            bool IsDisplay,
            bool IsSysadmin = false,
            bool IsGuest = false,
            long? GuestId = null,
            string? GuestNickname = null);

        private static string? TryExtractErrorCode(object? result2)
        {
            if (result2 is JsonElement elem && elem.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in elem.EnumerateObject())
                {
                    if (string.Equals(prop.Name, "Code", StringComparison.OrdinalIgnoreCase) &&
                        prop.Value.ValueKind == JsonValueKind.String)
                    {
                        var val = prop.Value.GetString()?.Trim();
                        if (!string.IsNullOrEmpty(val)) return val;
                    }
                }
            }
            return null;
        }

        private static async Task<HttpResponseData> WriteEnvelopeAsync(
            HttpRequestData req,
            HttpStatusCode statusCode,
            int returnValue,
            string returnDescription,
            object? result2 = null,
            string? code = null)
        {
            string? effectiveCode = code ?? TryExtractErrorCode(result2);
            object envelope = effectiveCode != null
                ? new
                {
                    ReturnValue = returnValue,
                    ReturnDescription = returnDescription,
                    Code = effectiveCode,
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

        private static async Task<List<Dictionary<string, object?>>> ReadResultSetAsync(SqlDataReader reader)
        {
            var list = new List<Dictionary<string, object?>>();
            while (await reader.ReadAsync())
            {
                var row = new Dictionary<string, object?>(reader.FieldCount);
                for (int i = 0; i < reader.FieldCount; i++)
                {
                    var val = reader.GetValue(i);
                    row[reader.GetName(i)] = val == DBNull.Value ? null : val;
                }
                list.Add(row);
            }
            return list;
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
            return new CallerIdentity(userId, deviceKey, tokenEventId, false, isSysadmin);
        }

        private async Task<bool> ValidateDisplayTokenAsync(HttpRequestData req, long eventId)
        {
            string? displayToken = null;
            if (req.Headers.TryGetValues("X-Pta-Display-Token", out var headerValues))
            {
                displayToken = headerValues.FirstOrDefault()?.Trim();
            }
            else if (req.Headers.TryGetValues("Authorization", out var authValues))
            {
                var authHeader = authValues.FirstOrDefault();
                if (!string.IsNullOrEmpty(authHeader) && authHeader.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
                {
                    displayToken = authHeader.Substring("Bearer ".Length).Trim();
                }
            }

            if (string.IsNullOrEmpty(displayToken))
            {
                return false;
            }

            using var tokenConn = new SqlConnection(_connectionString);
            await tokenConn.OpenAsync();
            using var tokenCmd = new SqlCommand(@"
                UPDATE [PTA].[tblEventDisplayToken]
                SET [LastSeenUtc] = SYSUTCDATETIME(),
                    [ConnectedAtUtc] = COALESCE([ConnectedAtUtc], SYSUTCDATETIME())
                WHERE [Token] = @Token
                  AND [EventID] = @EventID
                  AND [ActiveFlg] = 1
                  AND [TokenActiveFlg] = 1
                  AND [ExpiresAtUtc] > SYSUTCDATETIME();
                SELECT @@ROWCOUNT;", tokenConn);
            tokenCmd.Parameters.AddWithValue("@Token", displayToken);
            tokenCmd.Parameters.AddWithValue("@EventID", eventId);
            var rows = Convert.ToInt32(await tokenCmd.ExecuteScalarAsync() ?? 0);
            return rows > 0;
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

        internal static string StripLocalFilePathForNonDj(string payloadJson)
        {
            try
            {
                var root = JsonNode.Parse(payloadJson) as JsonObject;
                if (root == null) return payloadJson;

                static void StripFromItem(JsonNode? node)
                {
                    if (node is JsonObject obj && obj.ContainsKey("LocalFilePath"))
                    {
                        obj["LocalFilePath"] = null;
                    }
                }

                StripFromItem(root["NowPlaying"]);
                StripFromItem(root["NextUp"]);

                if (root["Setlist"] is JsonArray setlistArr)
                {
                    foreach (var item in setlistArr) StripFromItem(item);
                }

                if (root["RecentlyPlayed"] is JsonArray recentArr)
                {
                    foreach (var item in recentArr) StripFromItem(item);
                }

                return root.ToJsonString(JsonOpts);
            }
            catch
            {
                return payloadJson;
            }
        }

        // =====================================================================
        // 1. GET /api/ap/event/{eventId} — Full state for DJ, audience, display
        // =====================================================================
        [Function("GetAfterpartyState")]
        public async Task<HttpResponseData> GetAfterpartyState(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/event/{eventId}")] HttpRequestData req,
            long eventId)
        {
            if (eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen EventID.");
            }

            var identity = ExtractJwtIdentity(req, _jwtSecret);
            bool isDisplay = false;
            AfterpartyGuestIdentity? guest = null;

            if (identity.UserId == null)
            {
                guest = await AfterpartyGuestAuth.TryAuthenticateGuestAsync(_connectionString, req, req.FunctionContext.CancellationToken);
                if (guest != null)
                {
                    if (guest.EventId != eventId)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez a vendég-token másik eseményhez tartozik.");
                    }

                    identity = new CallerIdentity(
                        UserId: null,
                        DeviceKey: guest.DeviceKey,
                        TokenEventId: guest.EventId,
                        IsDisplay: false,
                        IsSysadmin: false,
                        IsGuest: true,
                        GuestId: guest.GuestId,
                        GuestNickname: guest.Nickname);
                }
                else
                {
                    isDisplay = await ValidateDisplayTokenAsync(req, eventId);
                    if (!isDisplay)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt hitelesítési token!");
                    }
                }
            }
            else if (identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync();
                using var cmd = new SqlCommand("[AP].[spGetAfterpartyState]", conn);
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.AddWithValue("@EventID", eventId);
                cmd.Parameters.AddWithValue("@UserID", identity.UserId.HasValue ? (object)identity.UserId.Value : DBNull.Value);
                cmd.Parameters.AddWithValue("@DeviceKey", !string.IsNullOrEmpty(identity.DeviceKey) ? (object)identity.DeviceKey : DBNull.Value);
                cmd.Parameters.AddWithValue("@IsDisplay", isDisplay ? 1 : 0);
                cmd.Parameters.AddWithValue("@IsGuest", identity.IsGuest ? 1 : 0);
                cmd.Parameters.AddWithValue("@GuestNickname", !string.IsNullOrEmpty(identity.GuestNickname) ? (object)identity.GuestNickname : DBNull.Value);

                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba.";
                string callerRole = isDisplay ? "display" : "audience";
                int myWishCount = 0;

                Dictionary<string, object?>? session = null;
                var setlist = new List<Dictionary<string, object?>>();
                var recentlyPlayed = new List<Dictionary<string, object?>>();
                var wishes = new List<Dictionary<string, object?>>();

                using (var reader = await cmd.ExecuteReaderAsync())
                {
                    if (await reader.ReadAsync())
                    {
                        returnValue = Convert.ToInt32(reader["ReturnValue"]);
                        returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                        if (returnValue == 1)
                        {
                            callerRole = reader["CallerRole"]?.ToString() ?? callerRole;
                            myWishCount = reader["MyWishCount"] != DBNull.Value ? Convert.ToInt32(reader["MyWishCount"]) : 0;
                        }
                    }

                    if (returnValue != 1)
                    {
                        return await WriteEnvelopeAsync(req, MapSqlErrorStatus(returnValue), -1, returnDescription);
                    }

                    if (await reader.NextResultAsync())
                    {
                        var sessionRows = await ReadResultSetAsync(reader);
                        if (sessionRows.Count > 0) session = sessionRows[0];
                    }

                    if (await reader.NextResultAsync())
                    {
                        setlist = await ReadResultSetAsync(reader);
                    }

                    if (await reader.NextResultAsync())
                    {
                        recentlyPlayed = await ReadResultSetAsync(reader);
                    }

                    if (await reader.NextResultAsync())
                    {
                        wishes = await ReadResultSetAsync(reader);
                    }
                }

                var nowPlaying = setlist.FirstOrDefault(row =>
                    row.TryGetValue("Status", out var st) &&
                    string.Equals(st?.ToString(), "Playing", StringComparison.OrdinalIgnoreCase));

                var nextUp = setlist.FirstOrDefault(row =>
                    row.TryGetValue("Status", out var st) &&
                    string.Equals(st?.ToString(), "Queued", StringComparison.OrdinalIgnoreCase));

                var pendingWishes = wishes
                    .Where(w => w.TryGetValue("Status", out var st) &&
                                string.Equals(st?.ToString(), "Pending", StringComparison.OrdinalIgnoreCase))
                    .ToList();

                var result2 = new Dictionary<string, object?>
                {
                    ["ServerUtcNow"] = DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture),
                    ["EventId"] = eventId,
                    ["CallerRole"] = callerRole,
                    ["IsGuest"] = identity.IsGuest,
                    ["GuestNickname"] = identity.IsGuest ? identity.GuestNickname : null,
                    ["Session"] = session,
                    ["NowPlaying"] = nowPlaying,
                    ["NextUp"] = nextUp,
                    ["Setlist"] = setlist,
                    ["RecentlyPlayed"] = recentlyPlayed,
                    ["PendingWishes"] = pendingWishes,
                    ["Wishes"] = wishes,
                    ["MyWishCount"] = myWishCount
                };

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", result2);
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "GetAfterpartyState SQL error for EventID={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetAfterpartyState error for EventID={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2. GET /api/ap/tracks/{eventId} — DJ track catalog browse / search
        // =====================================================================
        [Function("ListAfterpartyTracks")]
        public async Task<HttpResponseData> ListAfterpartyTracks(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/tracks/{eventId}")] HttpRequestData req,
            long eventId)
        {
            if (eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen EventID.");
            }

            var identity = ExtractJwtIdentity(req, _jwtSecret);
            if (identity.UserId == null)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt bejelentkezési token!");
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? searchQuery = queryDict["q"] ?? queryDict["query"];
            string? sourceType = queryDict["sourceType"] ?? queryDict["SourceType"];

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync();
                using var cmd = new SqlCommand("[AP].[spListTracks]", conn);
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.AddWithValue("@EventID", eventId);
                cmd.Parameters.AddWithValue("@UserID", identity.UserId.Value);
                cmd.Parameters.AddWithValue("@Query", !string.IsNullOrWhiteSpace(searchQuery) ? (object)searchQuery.Trim() : DBNull.Value);
                cmd.Parameters.AddWithValue("@SourceType", !string.IsNullOrWhiteSpace(sourceType) ? (object)sourceType.Trim() : DBNull.Value);

                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba.";
                var tracks = new List<Dictionary<string, object?>>();

                using (var reader = await cmd.ExecuteReaderAsync())
                {
                    if (await reader.ReadAsync())
                    {
                        returnValue = Convert.ToInt32(reader["ReturnValue"]);
                        returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                    }

                    if (returnValue != 1)
                    {
                        return await WriteEnvelopeAsync(req, MapSqlErrorStatus(returnValue), -1, returnDescription);
                    }

                    if (await reader.NextResultAsync())
                    {
                        tracks = await ReadResultSetAsync(reader);
                    }
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    EventId = eventId,
                    Tracks = tracks
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "ListAfterpartyTracks SQL error for EventID={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "ListAfterpartyTracks error for EventID={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2b. GET /api/ap/catalog — Global master catalog search (DJ, Audience & Guest)
        // =====================================================================
        [Function("SearchAfterpartyCatalog")]
        public async Task<HttpResponseData> SearchAfterpartyCatalog(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/catalog")] HttpRequestData req)
        {
            var identity = ExtractJwtIdentity(req, _jwtSecret);
            if (identity.UserId == null)
            {
                var guest = await AfterpartyGuestAuth.TryAuthenticateGuestAsync(_connectionString, req, req.FunctionContext.CancellationToken);
                if (guest == null)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt hitelesítési token!");
                }

                identity = new CallerIdentity(
                    UserId: null,
                    DeviceKey: guest.DeviceKey,
                    TokenEventId: guest.EventId,
                    IsDisplay: false,
                    IsSysadmin: false,
                    IsGuest: true,
                    GuestId: guest.GuestId,
                    GuestNickname: guest.Nickname);
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? q = queryDict["q"] ?? queryDict["query"];
            string? era = queryDict["era"];
            string? genre = queryDict["genre"];
            string? hungarianRaw = queryDict["hungarian"];
            string? skipRaw = queryDict["skip"];
            string? takeRaw = queryDict["take"];
            string? eventIdRaw = queryDict["eventId"] ?? queryDict["eventID"];
            string? sortRaw = queryDict["sort"];

            bool? isHungarian = null;
            if (!string.IsNullOrWhiteSpace(hungarianRaw))
            {
                var h = hungarianRaw.Trim().ToLowerInvariant();
                if (h is "true" or "1")
                {
                    isHungarian = true;
                }
                else if (h is "false" or "0")
                {
                    isHungarian = false;
                }
                else if (h != "all")
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen hungarian paraméter (true, false vagy all).");
                }
            }

            int skip = 0;
            if (!string.IsNullOrWhiteSpace(skipRaw))
            {
                if (!int.TryParse(skipRaw.Trim(), out skip) || skip < 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen skip paraméter.");
                }
            }

            int take = 50;
            if (!string.IsNullOrWhiteSpace(takeRaw))
            {
                if (!int.TryParse(takeRaw.Trim(), out take) || take <= 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen take paraméter.");
                }
                if (take > 200) take = 200;
            }

            long? eventId = null;
            if (!string.IsNullOrWhiteSpace(eventIdRaw))
            {
                if (!long.TryParse(eventIdRaw.Trim(), out long parsedEventId) || parsedEventId <= 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen eventId paraméter.");
                }
                eventId = parsedEventId;
            }

            string? sort = null;
            if (!string.IsNullOrWhiteSpace(sortRaw))
            {
                var s = sortRaw.Trim().ToLowerInvariant();
                if (s is "popularity" or "artist")
                {
                    sort = s;
                }
                else
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen sort paraméter (artist vagy popularity).");
                }
            }

            if (identity.IsGuest)
            {
                if (eventId.HasValue && identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId.Value)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez a vendég-token másik eseményhez tartozik.");
                }
                eventId ??= identity.TokenEventId;
            }
            else if (identity.TokenEventId.HasValue)
            {
                if (eventId.HasValue && identity.TokenEventId.Value != eventId.Value)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
                }
                if (!eventId.HasValue)
                {
                    eventId = identity.TokenEventId.Value;
                }
            }

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync();
                using var cmd = new SqlCommand("[AP].[spSearchCatalog]", conn);
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.AddWithValue("@UserID", identity.UserId.HasValue ? (object)identity.UserId.Value : DBNull.Value);
                cmd.Parameters.AddWithValue("@IsSysadmin", (!identity.IsGuest && identity.IsSysadmin) ? 1 : 0);
                cmd.Parameters.AddWithValue("@EventID", eventId.HasValue ? (object)eventId.Value : DBNull.Value);
                cmd.Parameters.AddWithValue("@Query", !string.IsNullOrWhiteSpace(q) ? (object)q.Trim() : DBNull.Value);
                cmd.Parameters.AddWithValue("@EraCode", !string.IsNullOrWhiteSpace(era) ? (object)era.Trim() : DBNull.Value);
                cmd.Parameters.AddWithValue("@GenreCode", !string.IsNullOrWhiteSpace(genre) ? (object)genre.Trim() : DBNull.Value);
                cmd.Parameters.AddWithValue("@IsHungarian", isHungarian.HasValue ? (object)(isHungarian.Value ? 1 : 0) : DBNull.Value);
                cmd.Parameters.AddWithValue("@Skip", skip);
                cmd.Parameters.AddWithValue("@Take", take);
                cmd.Parameters.AddWithValue("@Sort", !string.IsNullOrWhiteSpace(sort) ? (object)sort : DBNull.Value);
                cmd.Parameters.AddWithValue("@IsGuest", identity.IsGuest ? 1 : 0);

                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba.";
                int total = 0;
                bool callerIsDj = false;
                var items = new List<Dictionary<string, object?>>();

                using (var reader = await cmd.ExecuteReaderAsync())
                {
                    if (await reader.ReadAsync())
                    {
                        returnValue = Convert.ToInt32(reader["ReturnValue"]);
                        returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                        if (returnValue == 1)
                        {
                            if (reader["Total"] != DBNull.Value)
                            {
                                total = Convert.ToInt32(reader["Total"]);
                            }
                            for (int i = 0; i < reader.FieldCount; i++)
                            {
                                if (string.Equals(reader.GetName(i), "CallerIsDJ", StringComparison.OrdinalIgnoreCase) && !reader.IsDBNull(i))
                                {
                                    callerIsDj = Convert.ToBoolean(reader.GetValue(i));
                                    break;
                                }
                            }
                        }
                    }

                    if (returnValue != 1)
                    {
                        return await WriteEnvelopeAsync(req, MapSqlErrorStatus(returnValue), -1, returnDescription);
                    }

                    if (await reader.NextResultAsync())
                    {
                        items = await ReadResultSetAsync(reader);
                    }
                }

                if (!eventId.HasValue)
                {
                    foreach (var item in items)
                    {
                        item.Remove("InEventPool");
                        item.Remove("AlreadyOn");
                    }
                }

                if (callerIsDj)
                {
                    EnsureMediaBlobUrlMapped(items);
                }
                else
                {
                    // Guest / audience: strictly strip LocalFilePath, MediaBlobUrl, SourceFileName
                    foreach (var item in items)
                    {
                        item.Remove("MediaBlobUrl");
                        item.Remove("LocalFilePath");
                        item.Remove("SourceFileName");
                    }
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    Total = total,
                    Items = items
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "SearchAfterpartyCatalog SQL error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "SearchAfterpartyCatalog error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2c. GET /api/ap/catalog/lookups — Phase A Eras & Genres (open read)
        // =====================================================================
        [Function("GetAfterpartyCatalogLookups")]
        public async Task<HttpResponseData> GetAfterpartyCatalogLookups(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/catalog/lookups")] HttpRequestData req)
        {
            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync();
                using var cmd = new SqlCommand("[AP].[spGetCatalogLookups]", conn);
                cmd.CommandType = CommandType.StoredProcedure;

                var eras = new List<Dictionary<string, object?>>();
                var genres = new List<Dictionary<string, object?>>();

                using (var reader = await cmd.ExecuteReaderAsync())
                {
                    eras = await ReadResultSetAsync(reader);
                    if (await reader.NextResultAsync())
                    {
                        genres = await ReadResultSetAsync(reader);
                    }
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    Eras = eras,
                    Genres = genres
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "GetAfterpartyCatalogLookups SQL error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetAfterpartyCatalogLookups error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2d. GET /api/ap/event/{eventId}/pool — Phase A event track pool (DJ)
        // =====================================================================
        [Function("GetAfterpartyEventTrackPool")]
        public async Task<HttpResponseData> GetAfterpartyEventTrackPool(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/event/{eventId}/pool")] HttpRequestData req,
            long eventId)
        {
            if (eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen EventID.");
            }

            var identity = ExtractJwtIdentity(req, _jwtSecret);
            if (identity.UserId == null)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt bejelentkezési token!");
            }

            if (identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync();
                using var cmd = new SqlCommand("[AP].[spGetEventTrackPool]", conn);
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.AddWithValue("@EventID", eventId);
                cmd.Parameters.AddWithValue("@UserID", identity.UserId.Value);
                cmd.Parameters.AddWithValue("@IsSysadmin", identity.IsSysadmin ? 1 : 0);

                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba.";
                long? sessionId = null;
                var items = new List<Dictionary<string, object?>>();

                using (var reader = await cmd.ExecuteReaderAsync())
                {
                    if (await reader.ReadAsync())
                    {
                        returnValue = Convert.ToInt32(reader["ReturnValue"]);
                        returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                        if (returnValue == 1 && reader["SessionId"] != DBNull.Value)
                        {
                            sessionId = Convert.ToInt64(reader["SessionId"]);
                        }
                    }

                    if (returnValue != 1)
                    {
                        return await WriteEnvelopeAsync(req, MapSqlErrorStatus(returnValue), -1, returnDescription);
                    }

                    if (await reader.NextResultAsync())
                    {
                        items = await ReadResultSetAsync(reader);
                    }
                }

                EnsureMediaBlobUrlMapped(items);

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    EventId = eventId,
                    SessionId = sessionId,
                    Items = items
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "GetAfterpartyEventTrackPool SQL error for EventID={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetAfterpartyEventTrackPool error for EventID={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2e. GET /api/ap/catalog/{catalogTrackId}/playback-hint — DJ playback hint
        // =====================================================================
        [Function("GetAfterpartyCatalogPlaybackHint")]
        public async Task<HttpResponseData> GetAfterpartyCatalogPlaybackHint(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/catalog/{catalogTrackId:long}/playback-hint")] HttpRequestData req,
            long catalogTrackId)
        {
            if (catalogTrackId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen CatalogTrackId.");
            }

            var identity = ExtractJwtIdentity(req, _jwtSecret);
            if (identity.UserId == null)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt bejelentkezési token!");
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? eventIdRaw = queryDict["eventId"] ?? queryDict["eventID"];
            long? eventId = null;
            if (!string.IsNullOrWhiteSpace(eventIdRaw))
            {
                if (!long.TryParse(eventIdRaw.Trim(), out long parsedEventId) || parsedEventId <= 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen eventId paraméter.");
                }
                eventId = parsedEventId;
            }

            if (identity.TokenEventId.HasValue)
            {
                if (eventId.HasValue && identity.TokenEventId.Value != eventId.Value)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
                }
                if (!eventId.HasValue)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Eszköz-tokennel a globális katalógus nem érhető el.");
                }
            }

            try
            {
                string? artist = null;
                string? title = null;
                string? mediaBlobUrl = null;
                string? cachedYouTubeVideoId = null;

                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync(req.FunctionContext.CancellationToken);

                    if (!identity.IsSysadmin)
                    {
                        bool isDj = await IsUserDjAsync(conn, identity.UserId.Value, eventId, req.FunctionContext.CancellationToken);
                        if (!isDj)
                        {
                            return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nincs DJ vagy szervezői jogosultságod a lejátszási tipp lekérdezéséhez.");
                        }
                    }

                    using var cmd = new SqlCommand(@"
                        DECLARE @HasMedia BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NOT NULL THEN 1 ELSE 0 END;
                        DECLARE @HasYt BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL THEN 1 ELSE 0 END;
                        DECLARE @Sql NVARCHAR(MAX) = N'SELECT TOP 1 Artist, Title, '
                            + CASE WHEN @HasMedia = 1 THEN N'NULLIF(LTRIM(RTRIM(MediaBlobUrl)), N'''') AS MediaBlobUrl, ' ELSE N'CAST(NULL AS NVARCHAR(512)) AS MediaBlobUrl, ' END
                            + CASE WHEN @HasYt = 1 THEN N'NULLIF(LTRIM(RTRIM(YouTubeVideoId)), N'''') AS YouTubeVideoId ' ELSE N'CAST(NULL AS NVARCHAR(32)) AS YouTubeVideoId ' END
                            + N'FROM [AP].[CatalogTracks] WHERE Id = @CatId AND ActiveFlg = 1;';
                        EXEC sp_executesql @Sql, N'@CatId BIGINT', @CatId = @CatalogTrackId;", conn);
                    cmd.Parameters.AddWithValue("@CatalogTrackId", catalogTrackId);

                    using var reader = await cmd.ExecuteReaderAsync(req.FunctionContext.CancellationToken);
                    if (!await reader.ReadAsync(req.FunctionContext.CancellationToken))
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.NotFound, -1, "A kiválasztott katalógusszám nem található.");
                    }

                    artist = reader["Artist"] == DBNull.Value ? string.Empty : reader["Artist"]?.ToString() ?? string.Empty;
                    title = reader["Title"] == DBNull.Value ? string.Empty : reader["Title"]?.ToString() ?? string.Empty;
                    mediaBlobUrl = reader["MediaBlobUrl"] == DBNull.Value ? null : reader["MediaBlobUrl"]?.ToString()?.Trim();
                    if (string.IsNullOrEmpty(mediaBlobUrl)) mediaBlobUrl = null;
                    cachedYouTubeVideoId = reader["YouTubeVideoId"] == DBNull.Value ? null : reader["YouTubeVideoId"]?.ToString()?.Trim();
                    if (string.IsNullOrEmpty(cachedYouTubeVideoId)) cachedYouTubeVideoId = null;
                }

                if (!string.IsNullOrWhiteSpace(mediaBlobUrl))
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                    {
                        CatalogTrackId = catalogTrackId,
                        SourceType = "Local",
                        LocalFilePath = mediaBlobUrl,
                        MediaBlobUrl = mediaBlobUrl,
                        YouTubeVideoId = cachedYouTubeVideoId,
                        FromCache = true
                    });
                }

                if (!string.IsNullOrWhiteSpace(cachedYouTubeVideoId))
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                    {
                        CatalogTrackId = catalogTrackId,
                        SourceType = "YouTube",
                        LocalFilePath = (string?)null,
                        MediaBlobUrl = (string?)null,
                        YouTubeVideoId = cachedYouTubeVideoId,
                        FromCache = true
                    });
                }

                string? resolvedVideoId = await _youTubeResolver.ResolveVideoIdAsync(
                    artist ?? string.Empty,
                    title ?? string.Empty,
                    req.FunctionContext.CancellationToken);

                if (!string.IsNullOrWhiteSpace(resolvedVideoId))
                {
                    try
                    {
                        using var updateConn = new SqlConnection(_connectionString);
                        await updateConn.OpenAsync(req.FunctionContext.CancellationToken);
                        using var updateCmd = new SqlCommand(@"
                            IF COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL
                            BEGIN
                                EXEC sp_executesql
                                    N'UPDATE [AP].[CatalogTracks] SET YouTubeVideoId = @Yt, UpdatedAt = SYSDATETIMEOFFSET() WHERE Id = @CatId AND YouTubeVideoId IS NULL;',
                                    N'@Yt NVARCHAR(32), @CatId BIGINT',
                                    @Yt = @YouTubeVideoId,
                                    @CatId = @CatalogTrackId;
                            END", updateConn);
                        updateCmd.Parameters.AddWithValue("@YouTubeVideoId", resolvedVideoId);
                        updateCmd.Parameters.AddWithValue("@CatalogTrackId", catalogTrackId);
                        await updateCmd.ExecuteNonQueryAsync(req.FunctionContext.CancellationToken);
                    }
                    catch (Exception cacheEx)
                    {
                        _logger.LogWarning(cacheEx, "Failed to cache YouTubeVideoId for CatalogTrackId={CatalogTrackId}", catalogTrackId);
                    }
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    CatalogTrackId = catalogTrackId,
                    SourceType = !string.IsNullOrWhiteSpace(resolvedVideoId) ? "YouTube" : "Text",
                    LocalFilePath = (string?)null,
                    MediaBlobUrl = (string?)null,
                    YouTubeVideoId = resolvedVideoId,
                    FromCache = false
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "GetAfterpartyCatalogPlaybackHint SQL error for CatalogTrackId={CatalogTrackId}", catalogTrackId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetAfterpartyCatalogPlaybackHint error for CatalogTrackId={CatalogTrackId}", catalogTrackId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 3. POST /api/ap/session/change — All DJ & audience mutations + SignalR
        // =====================================================================
        [Function("ChangeAfterpartySession")]
        public async Task<HttpResponseData> ChangeAfterpartySession(
            [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "ap/session/change")] HttpRequestData req)
        {
            var identity = ExtractJwtIdentity(req, _jwtSecret);
            if (identity.UserId == null)
            {
                var guest = await AfterpartyGuestAuth.TryAuthenticateGuestAsync(_connectionString, req, req.FunctionContext.CancellationToken);
                if (guest == null)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt hitelesítési token!");
                }

                identity = new CallerIdentity(
                    UserId: null,
                    DeviceKey: guest.DeviceKey,
                    TokenEventId: guest.EventId,
                    IsDisplay: false,
                    IsSysadmin: false,
                    IsGuest: true,
                    GuestId: guest.GuestId,
                    GuestNickname: guest.Nickname);
            }

            string requestBody = await new StreamReader(req.Body).ReadToEndAsync();
            if (string.IsNullOrWhiteSpace(requestBody))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Üres kérés: EventID és Action megadása kötelező.");
            }

            long eventId = 0;
            string? action = null;
            JsonElement payloadElement = default;

            try
            {
                using var doc = JsonDocument.Parse(requestBody);
                if (doc.RootElement.ValueKind != JsonValueKind.Object)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen JSON objektum.");
                }

                foreach (var prop in doc.RootElement.EnumerateObject())
                {
                    if (string.Equals(prop.Name, "EventID", StringComparison.OrdinalIgnoreCase) &&
                        prop.Value.ValueKind == JsonValueKind.Number &&
                        prop.Value.TryGetInt64(out long parsedEventId))
                    {
                        eventId = parsedEventId;
                    }
                    else if (string.Equals(prop.Name, "Action", StringComparison.OrdinalIgnoreCase) &&
                             prop.Value.ValueKind == JsonValueKind.String)
                    {
                        action = prop.Value.GetString()?.Trim();
                    }
                    else if (string.Equals(prop.Name, "Payload", StringComparison.OrdinalIgnoreCase))
                    {
                        payloadElement = prop.Value.Clone();
                    }
                }
            }
            catch (JsonException)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Hibás JSON formátum.");
            }

            if (eventId <= 0 || string.IsNullOrWhiteSpace(action))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "EventID és Action megadása kötelező.");
            }

            if (identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                string mismatchMsg = identity.IsGuest
                    ? "Ez a vendég-token másik eseményhez tartozik."
                    : "Ez az eszköz-token másik eseményhez tartozik.";
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, mismatchMsg);
            }

            if (identity.IsGuest &&
                !string.Equals(action, "Ap.SetReaction", StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(action, "Ap.SubmitWish", StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(action, "Ap.SetWishVote", StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(action, "Ap.ToggleWishVote", StringComparison.OrdinalIgnoreCase))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nincs DJ vagy szervezői jogosultságod ehhez a művelethez.");
            }

            // Parse Spotify / YouTube links deterministically on the server (Phase 1: no external API calls)
            // and sanitize/validate Ap.SubmitWish payload (Title 2..200, Artist max 200, ExternalId, Source, HTML/control-char strip)
            string? parsedSourceType = null;
            string? parsedSpotifyTrackId = null;
            string? parsedYouTubeVideoId = null;
            string effectiveRequestBody = requestBody;

            if (string.Equals(action, "Ap.SubmitWish", StringComparison.OrdinalIgnoreCase))
            {
                if (payloadElement.ValueKind != JsonValueKind.Object)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A szám címe kötelező (2–200 karakter).");
                }

                bool hasExplicitTitle = HasPropertyIgnoreCase(payloadElement, "Title");
                string? rawTitleInput = ReadStringProp(payloadElement, "Title");
                string? rawArtistInput = ReadStringProp(payloadElement, "Artist");
                string? rawQueryInput = ReadStringProp(payloadElement, "Query")
                    ?? ReadStringProp(payloadElement, "RawQuery")
                    ?? ReadStringProp(payloadElement, "Url");
                string? rawExternalId = ReadStringProp(payloadElement, "ExternalId");
                string? rawSource = ReadStringProp(payloadElement, "Source")
                    ?? ReadStringProp(payloadElement, "SourceType");
                long? catalogTrackId = ReadInt64Prop(payloadElement, "CatalogTrackId");
                long? trackId = ReadInt64Prop(payloadElement, "TrackId");

                var parsedLink = AfterpartyLinkParser.Parse(rawQueryInput);
                parsedSpotifyTrackId = parsedLink.SpotifyTrackId;
                parsedYouTubeVideoId = parsedLink.YouTubeVideoId;

                string? directYt = ReadStringProp(payloadElement, "YouTubeVideoId")
                    ?? ReadStringProp(payloadElement, "VideoId");
                if (string.IsNullOrWhiteSpace(parsedYouTubeVideoId) && !string.IsNullOrWhiteSpace(directYt))
                {
                    string? normalizedYt = AfterpartyYouTubeResolver.NormalizeVideoId(directYt);
                    if (!string.IsNullOrWhiteSpace(normalizedYt))
                    {
                        parsedYouTubeVideoId = normalizedYt;
                    }
                }

                string? directSp = ReadStringProp(payloadElement, "SpotifyTrackId");
                if (string.IsNullOrWhiteSpace(parsedSpotifyTrackId) && !string.IsNullOrWhiteSpace(directSp))
                {
                    parsedSpotifyTrackId = directSp.Trim();
                }

                string? sanitizedTitle = AfterpartyTrackNormalizer.SanitizeInputText(rawTitleInput);
                string? sanitizedArtist = AfterpartyTrackNormalizer.SanitizeInputText(rawArtistInput);
                string? sanitizedQuery = (parsedLink.SourceType == "YouTube" || parsedLink.SourceType == "Spotify")
                    ? rawQueryInput?.Trim()
                    : AfterpartyTrackNormalizer.SanitizeInputText(rawQueryInput);
                string? sanitizedExternalId = AfterpartyTrackNormalizer.SanitizeInputText(rawExternalId);
                string? sanitizedSource = AfterpartyTrackNormalizer.SanitizeInputText(rawSource);

                if (sanitizedArtist != null && sanitizedArtist.Length > 200)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Az előadó neve legfeljebb 200 karakter lehet.");
                }

                string? normalizedSource = null;
                if (sanitizedSource != null)
                {
                    normalizedSource = sanitizedSource.ToLowerInvariant() switch
                    {
                        "catalog" => "Catalog",
                        "deezer" => "Deezer",
                        "manual" => "Manual",
                        "local" => "Local",
                        "spotify" => "Spotify",
                        "youtube" => "YouTube",
                        "text" => "Text",
                        _ => null
                    };

                    if (normalizedSource == null)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen Source érték (Catalog, Deezer vagy Manual engedélyezett).");
                    }
                }

                if (sanitizedExternalId != null)
                {
                    if (sanitizedExternalId.Length > 100)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Az ExternalId legfeljebb 100 karakter lehet.");
                    }

                    if (sanitizedExternalId.StartsWith("deezer:", StringComparison.OrdinalIgnoreCase))
                    {
                        string deezerNum = sanitizedExternalId.Substring("deezer:".Length);
                        if (!Regex.IsMatch(deezerNum, @"^[0-9]{1,20}$"))
                        {
                            return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen Deezer ExternalId formátum (pl. deezer:123456).");
                        }
                        sanitizedExternalId = "deezer:" + deezerNum;
                    }
                    else if (!Regex.IsMatch(sanitizedExternalId, @"^[a-zA-Z0-9_-]{2,20}:[a-zA-Z0-9_-]{1,75}$"))
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen ExternalId formátum.");
                    }
                }

                bool hasLegacyIdentifier =
                    (catalogTrackId.HasValue && catalogTrackId.Value > 0) ||
                    (trackId.HasValue && trackId.Value > 0) ||
                    !string.IsNullOrWhiteSpace(sanitizedQuery) ||
                    !string.IsNullOrWhiteSpace(parsedYouTubeVideoId) ||
                    !string.IsNullOrWhiteSpace(parsedSpotifyTrackId);

                if (hasExplicitTitle || !hasLegacyIdentifier)
                {
                    if (string.IsNullOrWhiteSpace(sanitizedTitle) || sanitizedTitle.Length < 2)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A szám címe kötelező (2–200 karakter).");
                    }
                    if (sanitizedTitle.Length > 200)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A szám címe legfeljebb 200 karakter lehet.");
                    }
                }

                parsedSourceType = normalizedSource
                    ?? (catalogTrackId.HasValue && catalogTrackId.Value > 0 ? "Catalog" : null)
                    ?? (sanitizedExternalId != null && sanitizedExternalId.StartsWith("deezer:", StringComparison.OrdinalIgnoreCase) ? "Deezer" : null)
                    ?? (!string.IsNullOrWhiteSpace(parsedSpotifyTrackId) ? "Spotify" : null)
                    ?? (!string.IsNullOrWhiteSpace(parsedYouTubeVideoId) ? "YouTube" : null)
                    ?? (!string.IsNullOrWhiteSpace(sanitizedTitle) ? "Manual" : parsedLink.SourceType);

                try
                {
                    if (JsonNode.Parse(requestBody) is JsonObject rootObj &&
                        TryGetChildObjectIgnoreCase(rootObj, "Payload", out var payloadObj))
                    {
                        SetOrRemoveStringProp(payloadObj, "Title", sanitizedTitle);
                        SetOrRemoveStringProp(payloadObj, "Artist", sanitizedArtist);
                        SetOrRemoveStringProp(payloadObj, "ExternalId", sanitizedExternalId);
                        SetOrRemoveStringProp(payloadObj, "Source", parsedSourceType);
                        if (sanitizedQuery != null)
                        {
                            SetOrRemoveStringProp(payloadObj, "Query", sanitizedQuery);
                            RemovePropIgnoreCase(payloadObj, "RawQuery");
                            RemovePropIgnoreCase(payloadObj, "Url");
                        }
                        else if (HasPropertyIgnoreCase(payloadElement, "Query") ||
                                 HasPropertyIgnoreCase(payloadElement, "RawQuery") ||
                                 HasPropertyIgnoreCase(payloadElement, "Url"))
                        {
                            RemovePropIgnoreCase(payloadObj, "Query");
                            RemovePropIgnoreCase(payloadObj, "RawQuery");
                            RemovePropIgnoreCase(payloadObj, "Url");
                        }
                        effectiveRequestBody = rootObj.ToJsonString(JsonOpts);
                    }
                }
                catch
                {
                    // Fallback to original requestBody if JsonNode rewrite fails unexpectedly
                }
            }
            else if (payloadElement.ValueKind == JsonValueKind.Object)
            {
                if (string.Equals(action, "Ap.CreateTrack", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(action, "Ap.AddTrackToSetlist", StringComparison.OrdinalIgnoreCase))
                {
                    string? url = ReadStringProp(payloadElement, "Url");
                    if (!string.IsNullOrWhiteSpace(url))
                    {
                        var parsed = AfterpartyLinkParser.Parse(url);
                        if (parsed.SourceType != "Text")
                        {
                            parsedSourceType = parsed.SourceType;
                            parsedSpotifyTrackId = parsed.SpotifyTrackId;
                            parsedYouTubeVideoId = parsed.YouTubeVideoId;
                        }
                    }
                }
                else if (!identity.IsGuest &&
                         identity.UserId.HasValue &&
                         (string.Equals(action, "Ap.AddCatalogToSetlist", StringComparison.OrdinalIgnoreCase) ||
                          string.Equals(action, "Ap.AddPoolToSetlist", StringComparison.OrdinalIgnoreCase)))
                {
                    string? payloadYouTubeVideoId = ReadStringProp(payloadElement, "YouTubeVideoId");
                    if (string.IsNullOrWhiteSpace(payloadYouTubeVideoId) && _youTubeResolver.IsConfigured)
                    {
                        var lookup = await TryLookupCatalogTrackForPlaybackAsync(
                            action,
                            eventId,
                            identity.UserId.Value,
                            payloadElement,
                            req.FunctionContext.CancellationToken);

                        if (lookup != null)
                        {
                            if (!string.IsNullOrWhiteSpace(lookup.MediaBlobUrl))
                            {
                                // Primary MP3 catalog blob is present — skip YouTube Data API resolution;
                                // AP.spChangeAfterparty will set SourceType = 'Local', LocalFilePath = MediaBlobUrl.
                            }
                            else if (!string.IsNullOrWhiteSpace(lookup.CachedYouTubeVideoId))
                            {
                                parsedYouTubeVideoId = lookup.CachedYouTubeVideoId;
                                parsedSourceType = "YouTube";
                            }
                            else
                            {
                                string? resolvedVideoId = await _youTubeResolver.ResolveVideoIdAsync(
                                    lookup.Artist,
                                    lookup.Title,
                                    req.FunctionContext.CancellationToken);

                                if (!string.IsNullOrWhiteSpace(resolvedVideoId))
                                {
                                    parsedYouTubeVideoId = resolvedVideoId;
                                    parsedSourceType = "YouTube";
                                }
                            }
                        }
                    }
                }
            }

            try
            {
                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba.";
                string? resultJson = null;
                var rawOutbox = new List<(string TargetGroup, string EventName, string PayloadJson)>();

                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync();
                    using var cmd = new SqlCommand("[AP].[spChangeAfterparty]", conn);
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.Parameters.AddWithValue("@EventID", eventId);
                    cmd.Parameters.AddWithValue("@UserID", identity.UserId.HasValue ? (object)identity.UserId.Value : DBNull.Value);
                    cmd.Parameters.AddWithValue("@DeviceKey", !string.IsNullOrEmpty(identity.DeviceKey) ? (object)identity.DeviceKey : DBNull.Value);
                    cmd.Parameters.AddWithValue("@Action", action);
                    cmd.Parameters.AddWithValue("@Json", effectiveRequestBody);
                    cmd.Parameters.AddWithValue("@ParsedSourceType", parsedSourceType != null ? (object)parsedSourceType : DBNull.Value);
                    cmd.Parameters.AddWithValue("@ParsedSpotifyTrackId", parsedSpotifyTrackId != null ? (object)parsedSpotifyTrackId : DBNull.Value);
                    cmd.Parameters.AddWithValue("@ParsedYouTubeVideoId", parsedYouTubeVideoId != null ? (object)parsedYouTubeVideoId : DBNull.Value);
                    cmd.Parameters.AddWithValue("@AllowedBlobBaseUrl", _allowedApMediaBlobBaseUrl != null ? (object)_allowedApMediaBlobBaseUrl : DBNull.Value);
                    cmd.Parameters.AddWithValue("@IsSysadmin", (!identity.IsGuest && identity.IsSysadmin) ? 1 : 0);
                    cmd.Parameters.AddWithValue("@IsGuest", identity.IsGuest ? 1 : 0);
                    cmd.Parameters.AddWithValue("@GuestNickname", !string.IsNullOrEmpty(identity.GuestNickname) ? (object)identity.GuestNickname : DBNull.Value);

                    using var reader = await cmd.ExecuteReaderAsync();
                    if (await reader.ReadAsync())
                    {
                        returnValue = Convert.ToInt32(reader["ReturnValue"]);
                        returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                        resultJson = reader["ResultJson"] == DBNull.Value ? null : reader["ResultJson"]?.ToString();
                    }

                    if (returnValue == 1 && await reader.NextResultAsync())
                    {
                        while (await reader.ReadAsync())
                        {
                            var targetGroup = reader["TargetGroup"]?.ToString();
                            var eventName = reader["EventName"]?.ToString();
                            var payloadJson = reader["PayloadJson"]?.ToString();

                            if (!string.IsNullOrEmpty(targetGroup) &&
                                !string.IsNullOrEmpty(eventName) &&
                                !string.IsNullOrEmpty(payloadJson))
                            {
                                rawOutbox.Add((targetGroup, eventName, payloadJson));
                            }
                        }
                    }
                }

                // Publish SignalR outbox messages via Service Bus (exact same pattern as OlimpubGameEndpoints)
                if (returnValue == 1 && rawOutbox.Count > 0)
                {
                    if (_serviceBusClient != null)
                    {
                        var messages = new List<ServiceBusMessage>(rawOutbox.Count);
                        foreach (var (targetGroup, eventName, payloadJson) in rawOutbox)
                        {
                            string finalPayloadJson = payloadJson;
                            if (string.Equals(eventName, "Ap.Setlist", StringComparison.OrdinalIgnoreCase) &&
                                !targetGroup.EndsWith("_gamemaster", StringComparison.OrdinalIgnoreCase))
                            {
                                finalPayloadJson = StripLocalFilePathForNonDj(payloadJson);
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
                        await sender.SendMessagesAsync(messages);
                        _logger.LogInformation("Published {Count} Afterparty SignalR messages for EventID={EventId}, Action={Action}.",
                            messages.Count, eventId, action);
                    }
                    else
                    {
                        _logger.LogWarning("ServiceBusClient is not configured. Afterparty real-time updates will not be sent.");
                    }
                }

                object? result2 = null;
                if (!string.IsNullOrWhiteSpace(resultJson))
                {
                    try
                    {
                        result2 = JsonSerializer.Deserialize<JsonElement>(resultJson);
                    }
                    catch
                    {
                        result2 = null;
                    }
                }

                if (returnValue != 1)
                {
                    return await WriteEnvelopeAsync(req, MapSqlErrorStatus(returnValue), -1, returnDescription, result2);
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, returnDescription, result2);
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "ChangeAfterpartySession SQL error for EventID={EventId}, Action={Action}", eventId, action);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "ChangeAfterpartySession error for EventID={EventId}, Action={Action}", eventId, action);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        private static void EnsureMediaBlobUrlMapped(List<Dictionary<string, object?>> items)
        {
            foreach (var item in items)
            {
                if (item.TryGetValue("MediaBlobUrl", out var rawVal))
                {
                    var str = rawVal?.ToString()?.Trim();
                    item["MediaBlobUrl"] = string.IsNullOrEmpty(str) ? null : str;
                }
                else
                {
                    item["MediaBlobUrl"] = null;
                }
            }
        }

        private sealed record CatalogTrackLookup(string Artist, string Title, string? MediaBlobUrl, string? CachedYouTubeVideoId);

        private async Task<bool> IsUserDjAsync(SqlConnection conn, int userId, long? eventId, CancellationToken ct)
        {
            string sql = eventId.HasValue
                ? @"
                    SELECT TOP 1 1
                    FROM [EJ].[tblEventUser] eu
                    LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                    LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                    WHERE eu.EventID = @EventID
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
                      );"
                : @"
                    SELECT TOP 1 1
                    FROM [EJ].[tblEventUser] eu
                    INNER JOIN [EJ].[tblEvent] e ON e.id = eu.EventID AND e.ActiveFlg = 1
                    LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                    LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                    WHERE eu.UserID = @UserID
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
            if (eventId.HasValue)
            {
                cmd.Parameters.AddWithValue("@EventID", eventId.Value);
            }

            var result = await cmd.ExecuteScalarAsync(ct);
            return result != null && result != DBNull.Value;
        }

        private async Task<CatalogTrackLookup?> TryLookupCatalogTrackForPlaybackAsync(
            string action,
            long eventId,
            int userId,
            JsonElement payloadElement,
            CancellationToken ct)
        {
            try
            {
                bool isAddCatalog = string.Equals(action, "Ap.AddCatalogToSetlist", StringComparison.OrdinalIgnoreCase);
                long? catalogTrackId = ReadInt64Prop(payloadElement, "CatalogTrackId");
                long? poolItemId = !isAddCatalog
                    ? (ReadInt64Prop(payloadElement, "PoolItemId") ?? ReadInt64Prop(payloadElement, "PoolId"))
                    : null;

                if (isAddCatalog && (!catalogTrackId.HasValue || catalogTrackId.Value <= 0))
                {
                    return null;
                }

                if (!isAddCatalog &&
                    (!poolItemId.HasValue || poolItemId.Value <= 0) &&
                    (!catalogTrackId.HasValue || catalogTrackId.Value <= 0))
                {
                    return null;
                }

                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync(ct);

                // Ensure only DJs on this event trigger YouTube Data API resolution
                if (!await IsUserDjAsync(conn, userId, eventId, ct))
                {
                    return null;
                }

                bool lookupByPoolId = !isAddCatalog && poolItemId.HasValue && poolItemId.Value > 0;
                string sql = isAddCatalog
                    ? @"
                        DECLARE @HasMedia BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NOT NULL THEN 1 ELSE 0 END;
                        DECLARE @HasYt BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL THEN 1 ELSE 0 END;
                        DECLARE @Sql NVARCHAR(MAX) = N'SELECT TOP 1 Artist, Title, '
                            + CASE WHEN @HasMedia = 1 THEN N'NULLIF(LTRIM(RTRIM(MediaBlobUrl)), N'''') AS MediaBlobUrl, ' ELSE N'CAST(NULL AS NVARCHAR(512)) AS MediaBlobUrl, ' END
                            + CASE WHEN @HasYt = 1 THEN N'NULLIF(LTRIM(RTRIM(YouTubeVideoId)), N'''') AS YouTubeVideoId ' ELSE N'CAST(NULL AS NVARCHAR(32)) AS YouTubeVideoId ' END
                            + N'FROM [AP].[CatalogTracks] WHERE Id = @LookupId AND ActiveFlg = 1;';
                        EXEC sp_executesql @Sql, N'@LookupId BIGINT', @LookupId = @LookupId;"
                    : lookupByPoolId
                        ? @"
                            DECLARE @HasMedia BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NOT NULL THEN 1 ELSE 0 END;
                            DECLARE @HasYt BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL THEN 1 ELSE 0 END;
                            DECLARE @Sql NVARCHAR(MAX) = N'SELECT TOP 1 ct.Artist, ct.Title, '
                                + CASE WHEN @HasMedia = 1 THEN N'NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N'''') AS MediaBlobUrl, ' ELSE N'CAST(NULL AS NVARCHAR(512)) AS MediaBlobUrl, ' END
                                + CASE WHEN @HasYt = 1 THEN N'NULLIF(LTRIM(RTRIM(ct.YouTubeVideoId)), N'''') AS YouTubeVideoId ' ELSE N'CAST(NULL AS NVARCHAR(32)) AS YouTubeVideoId ' END
                                + N'FROM [AP].[EventTrackPool] p INNER JOIN [AP].[CatalogTracks] ct ON ct.Id = p.CatalogTrackId AND ct.ActiveFlg = 1 WHERE p.Id = @LookupId AND p.EventId = @EventId;';
                            EXEC sp_executesql @Sql, N'@LookupId BIGINT, @EventId BIGINT', @LookupId = @LookupId, @EventId = @EventId;"
                        : @"
                            DECLARE @HasMedia BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'MediaBlobUrl') IS NOT NULL THEN 1 ELSE 0 END;
                            DECLARE @HasYt BIT = CASE WHEN COL_LENGTH(N'AP.CatalogTracks', N'YouTubeVideoId') IS NOT NULL THEN 1 ELSE 0 END;
                            DECLARE @Sql NVARCHAR(MAX) = N'SELECT TOP 1 ct.Artist, ct.Title, '
                                + CASE WHEN @HasMedia = 1 THEN N'NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N'''') AS MediaBlobUrl, ' ELSE N'CAST(NULL AS NVARCHAR(512)) AS MediaBlobUrl, ' END
                                + CASE WHEN @HasYt = 1 THEN N'NULLIF(LTRIM(RTRIM(ct.YouTubeVideoId)), N'''') AS YouTubeVideoId ' ELSE N'CAST(NULL AS NVARCHAR(32)) AS YouTubeVideoId ' END
                                + N'FROM [AP].[EventTrackPool] p INNER JOIN [AP].[CatalogTracks] ct ON ct.Id = p.CatalogTrackId AND ct.ActiveFlg = 1 WHERE p.CatalogTrackId = @LookupId AND p.EventId = @EventId;';
                            EXEC sp_executesql @Sql, N'@LookupId BIGINT, @EventId BIGINT', @LookupId = @LookupId, @EventId = @EventId;";

                using var cmd = new SqlCommand(sql, conn);
                cmd.Parameters.AddWithValue("@LookupId", lookupByPoolId ? poolItemId!.Value : catalogTrackId!.Value);
                if (!isAddCatalog)
                {
                    cmd.Parameters.AddWithValue("@EventId", eventId);
                }

                using var reader = await cmd.ExecuteReaderAsync(ct);
                if (await reader.ReadAsync(ct))
                {
                    string artist = reader["Artist"] == DBNull.Value ? string.Empty : reader["Artist"]?.ToString() ?? string.Empty;
                    string title = reader["Title"] == DBNull.Value ? string.Empty : reader["Title"]?.ToString() ?? string.Empty;
                    string? mediaBlobUrl = reader["MediaBlobUrl"] == DBNull.Value ? null : reader["MediaBlobUrl"]?.ToString()?.Trim();
                    if (string.IsNullOrEmpty(mediaBlobUrl)) mediaBlobUrl = null;
                    string? cachedYt = reader["YouTubeVideoId"] == DBNull.Value ? null : reader["YouTubeVideoId"]?.ToString()?.Trim();
                    if (string.IsNullOrEmpty(cachedYt)) cachedYt = null;
                    return new CatalogTrackLookup(artist, title, mediaBlobUrl, cachedYt);
                }

                return null;
            }
            catch (Exception ex)
            {
                _logger.LogWarning(ex, "Catalog playback pre-lookup failed for Action={Action}, EventID={EventId}", action, eventId);
                return null;
            }
        }

        private static bool HasPropertyIgnoreCase(JsonElement obj, string propName)
        {
            if (obj.ValueKind != JsonValueKind.Object) return false;
            foreach (var p in obj.EnumerateObject())
            {
                if (string.Equals(p.Name, propName, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private static bool TryGetChildObjectIgnoreCase(JsonObject parent, string propName, out JsonObject child)
        {
            foreach (var kvp in parent)
            {
                if (string.Equals(kvp.Key, propName, StringComparison.OrdinalIgnoreCase) && kvp.Value is JsonObject obj)
                {
                    child = obj;
                    return true;
                }
            }
            child = null!;
            return false;
        }

        private static void RemovePropIgnoreCase(JsonObject obj, string propName)
        {
            var keysToRemove = obj
                .Where(kvp => string.Equals(kvp.Key, propName, StringComparison.OrdinalIgnoreCase))
                .Select(kvp => kvp.Key)
                .ToList();
            foreach (var key in keysToRemove)
            {
                obj.Remove(key);
            }
        }

        private static void SetOrRemoveStringProp(JsonObject obj, string canonicalName, string? value)
        {
            RemovePropIgnoreCase(obj, canonicalName);
            if (value != null)
            {
                obj[canonicalName] = value;
            }
        }

        private static string? ReadStringProp(JsonElement obj, string propName)
        {
            foreach (var p in obj.EnumerateObject())
            {
                if (string.Equals(p.Name, propName, StringComparison.OrdinalIgnoreCase) &&
                    p.Value.ValueKind == JsonValueKind.String)
                {
                    return p.Value.GetString();
                }
            }
            return null;
        }

        private static long? ReadInt64Prop(JsonElement obj, string propName)
        {
            foreach (var p in obj.EnumerateObject())
            {
                if (string.Equals(p.Name, propName, StringComparison.OrdinalIgnoreCase))
                {
                    if (p.Value.ValueKind == JsonValueKind.Number && p.Value.TryGetInt64(out long numVal))
                    {
                        return numVal;
                    }
                    if (p.Value.ValueKind == JsonValueKind.String &&
                        long.TryParse(p.Value.GetString()?.Trim(), out long strVal))
                    {
                        return strVal;
                    }
                }
            }
            return null;
        }
    }
}
