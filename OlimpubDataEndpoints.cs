using Azure.Storage.Blobs;
using Azure.Storage.Sas;
using System;
using System.Collections.Concurrent;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Extensions.Logging;
using System.Text.Json;
using System.Text.Json.Nodes;
using Microsoft.Data.SqlClient;
using System.Collections.Generic;
using System.Linq;

namespace EventJoy.Api
{
    public class OlimpubDataEndpoints
    {
        private static readonly TimeSpan ConnectionsCacheTtl = TimeSpan.FromSeconds(12);
        private const int MaxConcurrentConnectionProbes = 8;

        private sealed class CachedConnectionsSnapshot
        {
            public List<Dictionary<string, object?>> Players { get; init; } = new List<Dictionary<string, object?>>();
            public List<Dictionary<string, object?>> Displays { get; init; } = new List<Dictionary<string, object?>>();
            public Dictionary<string, object?> Totals { get; init; } = new Dictionary<string, object?>();
            public DateTime ExpiresAtUtc { get; init; }
        }

        private static readonly ConcurrentDictionary<long, CachedConnectionsSnapshot> _connectionsCache = new ConcurrentDictionary<long, CachedConnectionsSnapshot>();
        private static readonly ConcurrentDictionary<long, DateTime> _connectionsProbeValidUntilUtc = new ConcurrentDictionary<long, DateTime>();
        private static readonly ConcurrentDictionary<long, SemaphoreSlim> _connectionsEventLocks = new ConcurrentDictionary<long, SemaphoreSlim>();

        public static void InvalidateConnectionsCache(long eventId)
        {
            _connectionsCache.TryRemove(eventId, out _);
        }

        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly string _jwtSecret = Environment.GetEnvironmentVariable("JwtSecret") ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";
        private readonly string _storageConnectionString = Environment.GetEnvironmentVariable("AzureWebJobsStorage") ?? string.Empty;
        private readonly BlobContainerClient? _opMediaContainer;

        public OlimpubDataEndpoints(ILoggerFactory loggerFactory)
        {
            _logger = loggerFactory.CreateLogger<OlimpubDataEndpoints>();
            _connectionString = Environment.GetEnvironmentVariable("SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString app setting is missing.");
            if (!string.IsNullOrWhiteSpace(_storageConnectionString))
            {
                try
                {
                    _opMediaContainer = new BlobServiceClient(_storageConnectionString).GetBlobContainerClient("op-media");
                }
                catch { }
            }
        }

        private async Task<List<Dictionary<string, object?>>> ReadResultSetAsync(SqlDataReader reader)
        {
            var list = new List<Dictionary<string, object?>>();
            while (await reader.ReadAsync())
            {
                var dict = new Dictionary<string, object?>();
                for (int i = 0; i < reader.FieldCount; i++)
                {
                    var val = reader.GetValue(i);
                    dict.Add(reader.GetName(i), val == DBNull.Value ? null : val);
                }
                list.Add(dict);
            }
            return list;
        }

        private async Task<bool> ValidateDisplayTokenAsync(HttpRequestData req, long eventId)
        {
            string? displayToken = null;
            if (req.Headers.TryGetValues("X-Pta-Display-Token", out var headerValues))
            {
                displayToken = headerValues.FirstOrDefault();
            }
            else if (req.Headers.TryGetValues("Authorization", out var authValues))
            {
                var authHeader = authValues.FirstOrDefault();
                if (!string.IsNullOrEmpty(authHeader) && authHeader.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
                {
                    displayToken = authHeader.Substring("Bearer ".Length).Trim();
                }
            }

            if (string.IsNullOrEmpty(displayToken)) return false;

            using (var tokenConn = new SqlConnection(_connectionString))
            {
                await tokenConn.OpenAsync();
                using (var tokenCmd = new SqlCommand(@"
                    UPDATE [PTA].[tblEventDisplayToken]
                    SET [LastSeenUtc] = SYSUTCDATETIME(),
                        [ConnectedAtUtc] = COALESCE([ConnectedAtUtc], SYSUTCDATETIME())
                    WHERE [Token] = @Token
                      AND [EventID] = @EventID
                      AND [ActiveFlg] = 1
                      AND [TokenActiveFlg] = 1
                      AND [ExpiresAtUtc] > SYSUTCDATETIME();
                    SELECT @@ROWCOUNT;", tokenConn))
                {
                    tokenCmd.Parameters.AddWithValue("@Token", displayToken);
                    tokenCmd.Parameters.AddWithValue("@EventID", eventId);
                    var rows = Convert.ToInt32(await tokenCmd.ExecuteScalarAsync() ?? 0);
                    return rows > 0;
                }
            }
        }

        private async Task<bool> IsAuthorizedForConnectionsAsync(long eventId, int userId)
        {
            using var conn = new SqlConnection(_connectionString);
            await conn.OpenAsync();
            using var authCmd = new SqlCommand(@"
                SELECT CASE WHEN EXISTS (
                    SELECT 1
                    FROM [EJ].[tblEventUser] eu
                    JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                    JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                    WHERE eu.EventID = @EventID
                      AND eu.UserID = @UserID
                      AND eu.ActiveFlg = 1
                      AND (r.RoleTypeID IN (1, 2) OR r.id = 7)
                ) THEN 1 ELSE 0 END;", conn);
            authCmd.Parameters.AddWithValue("@EventID", eventId);
            authCmd.Parameters.AddWithValue("@UserID", userId);
            var scalar = await authCmd.ExecuteScalarAsync();
            return scalar != null && scalar != DBNull.Value && Convert.ToInt32(scalar) == 1;
        }

        private static void SweepExpiredConnectionsCacheIfNeeded(DateTime nowUtc)
        {
            if (_connectionsCache.Count <= 256) return;
            foreach (var kvp in _connectionsCache)
            {
                if (nowUtc >= kvp.Value.ExpiresAtUtc)
                {
                    _connectionsCache.TryRemove(kvp.Key, out _);
                }
            }
            foreach (var kvp in _connectionsProbeValidUntilUtc)
            {
                if (nowUtc >= kvp.Value)
                {
                    _connectionsProbeValidUntilUtc.TryRemove(kvp.Key, out _);
                }
            }
        }

        [Function("GetOlimpubConnections")]
        public async Task<HttpResponseData> GetConnections([HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "op/connections/{eventId}")] HttpRequestData req, long eventId)
        {
            int? userId = JwtValidator.ValidateTokenAndGetUserId(req, _jwtSecret);
            if (userId == null)
            {
                var unauthRes = req.CreateResponse(System.Net.HttpStatusCode.Unauthorized);
                await unauthRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = "Érvénytelen vagy lejárt bejelentkezési token!" });
                return unauthRes;
            }

            try
            {
                if (!await IsAuthorizedForConnectionsAsync(eventId, userId.Value))
                {
                    var forbiddenRes = req.CreateResponse(System.Net.HttpStatusCode.Forbidden);
                    await forbiddenRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = "Nincs megfelelő jogosultságod a kapcsolatok megtekintéséhez!" });
                    return forbiddenRes;
                }

                DateTime nowUtc = DateTime.UtcNow;
                if (_connectionsCache.TryGetValue(eventId, out var cached) && nowUtc < cached.ExpiresAtUtc)
                {
                    var cachedRes = req.CreateResponse(System.Net.HttpStatusCode.OK);
                    await cachedRes.WriteAsJsonAsync(new
                    {
                        Players = cached.Players,
                        Displays = cached.Displays,
                        Totals = cached.Totals
                    });
                    return cachedRes;
                }

                var eventLock = _connectionsEventLocks.GetOrAdd(eventId, _ => new SemaphoreSlim(1, 1));
                await eventLock.WaitAsync();
                CachedConnectionsSnapshot snapshot;
                try
                {
                    nowUtc = DateTime.UtcNow;
                    if (_connectionsCache.TryGetValue(eventId, out cached) && nowUtc < cached.ExpiresAtUtc)
                    {
                        snapshot = cached;
                    }
                    else
                    {
                        bool shouldProbeSignalR = !_connectionsProbeValidUntilUtc.TryGetValue(eventId, out var probeValidUntil)
                            || nowUtc >= probeValidUntil;

                        if (shouldProbeSignalR)
                        {
                            var activeConnIds = new List<string>();
                            using (var conn = new SqlConnection(_connectionString))
                            {
                                await conn.OpenAsync();
                                using (var checkCmd = new SqlCommand(@"
                                    SELECT [ConnectionId]
                                    FROM [OP].[tblClientConnection]
                                    WHERE [EventID] = @EventID AND [ActiveFlg] = 1;", conn))
                                {
                                    checkCmd.Parameters.AddWithValue("@EventID", eventId);
                                    using (var rdr = await checkCmd.ExecuteReaderAsync())
                                    {
                                        while (await rdr.ReadAsync())
                                        {
                                            var cid = rdr["ConnectionId"]?.ToString();
                                            if (!string.IsNullOrWhiteSpace(cid)) activeConnIds.Add(cid);
                                        }
                                    }
                                }

                                if (activeConnIds.Count > 0)
                                {
                                    using var probeGate = new SemaphoreSlim(MaxConcurrentConnectionProbes, MaxConcurrentConnectionProbes);
                                    var checks = await Task.WhenAll(activeConnIds.Select(async cid =>
                                    {
                                        await probeGate.WaitAsync();
                                        try
                                        {
                                            bool alive = await SignalRManagementHelper.IsConnectionAliveAsync(cid);
                                            return (ConnectionId: cid, Alive: alive);
                                        }
                                        finally
                                        {
                                            probeGate.Release();
                                        }
                                    }));

                                    var deadIds = checks.Where(x => !x.Alive).Select(x => x.ConnectionId).ToList();
                                    foreach (var deadId in deadIds)
                                    {
                                        using var pruneCmd = new SqlCommand("UPDATE [OP].[tblClientConnection] SET [ActiveFlg] = 0 WHERE [EventID] = @EventID AND [ConnectionId] = @ConnId;", conn);
                                        pruneCmd.Parameters.AddWithValue("@EventID", eventId);
                                        pruneCmd.Parameters.AddWithValue("@ConnId", deadId);
                                        await pruneCmd.ExecuteNonQueryAsync();
                                    }
                                }
                            }

                            _connectionsProbeValidUntilUtc[eventId] = DateTime.UtcNow.Add(ConnectionsCacheTtl);
                        }

                        List<Dictionary<string, object?>> players;
                        List<Dictionary<string, object?>> displays;
                        Dictionary<string, object?> totals = new Dictionary<string, object?>
                        {
                            ["PlayersOnline"] = 0,
                            ["PlayersInTeams"] = 0,
                            ["DisplaysOnline"] = 0
                        };

                        using (var conn = new SqlConnection(_connectionString))
                        {
                            await conn.OpenAsync();
                            using (var cmd = new SqlCommand("[OP].[spGetConnections]", conn))
                            {
                                cmd.CommandType = System.Data.CommandType.StoredProcedure;
                                cmd.Parameters.AddWithValue("@EventID", eventId);
                                cmd.Parameters.AddWithValue("@UserID", userId.Value);

                                using (var reader = await cmd.ExecuteReaderAsync())
                                {
                                    players = await ReadResultSetAsync(reader);
                                    if (await reader.NextResultAsync())
                                    {
                                        displays = await ReadResultSetAsync(reader);
                                    }
                                    else
                                    {
                                        displays = new List<Dictionary<string, object?>>();
                                    }

                                    if (await reader.NextResultAsync())
                                    {
                                        var totalsRows = await ReadResultSetAsync(reader);
                                        if (totalsRows.Count > 0)
                                        {
                                            totals = totalsRows[0];
                                        }
                                    }
                                }
                            }
                        }

                        DateTime expiresAtUtc = DateTime.UtcNow.Add(ConnectionsCacheTtl);
                        snapshot = new CachedConnectionsSnapshot
                        {
                            Players = players,
                            Displays = displays,
                            Totals = totals,
                            ExpiresAtUtc = expiresAtUtc
                        };
                        _connectionsCache[eventId] = snapshot;
                        SweepExpiredConnectionsCacheIfNeeded(DateTime.UtcNow);
                    }
                }
                finally
                {
                    eventLock.Release();
                }

                var response = req.CreateResponse(System.Net.HttpStatusCode.OK);
                await response.WriteAsJsonAsync(new
                {
                    Players = snapshot.Players,
                    Displays = snapshot.Displays,
                    Totals = snapshot.Totals
                });
                return response;
            }
            catch (SqlException ex) when (ex.Number == 50030)
            {
                var forbiddenRes = req.CreateResponse(System.Net.HttpStatusCode.Forbidden);
                await forbiddenRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = ex.Message });
                return forbiddenRes;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetOlimpubConnections error");
                var errRes = req.CreateResponse(System.Net.HttpStatusCode.InternalServerError);
                await errRes.WriteAsJsonAsync(new { Error = "Belső szerverhiba." });
                return errRes;
            }
        }

        [Function("GetOlimpubEvent")]
        public async Task<HttpResponseData> GetEvent([HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "op/event/{id}")] HttpRequestData req, long id)
        {
            int? userId = JwtValidator.ValidateTokenAndGetUserId(req, _jwtSecret);
            bool isDisplay = false;

            if (userId == null)
            {
                isDisplay = await ValidateDisplayTokenAsync(req, id);

                if (!isDisplay)
                {
                    var unauthRes = req.CreateResponse(System.Net.HttpStatusCode.Unauthorized);
                    await unauthRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = "Érvénytelen vagy lejárt bejelentkezési token!" });
                    return unauthRes;
                }
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? rawScope = queryDict["scope"] ?? queryDict["Scope"];
            string? scope = string.IsNullOrWhiteSpace(rawScope) ? null : rawScope.Split(',')[0].Trim().ToLowerInvariant();

            try
            {
                var responseDict = new Dictionary<string, object?>();
                var rawDatasets = new List<(string Name, List<Dictionary<string, object?>> Rows)>();

                bool isPrivileged = false;
                bool privilegeResolvedFromSql = false;

                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync();
                    using (var cmd = new SqlCommand("[OP].[spGetEventData]", conn))
                    {
                        cmd.CommandType = System.Data.CommandType.StoredProcedure;
                        cmd.Parameters.AddWithValue("@EventID", id);
                        cmd.Parameters.AddWithValue("@UserID", userId.HasValue ? (object)userId.Value : DBNull.Value);
                        cmd.Parameters.AddWithValue("@IsDisplay", isDisplay ? 1 : 0);
                        cmd.Parameters.AddWithValue("@Scope", !string.IsNullOrEmpty(scope) ? (object)scope : DBNull.Value);

                        using (var reader = await cmd.ExecuteReaderAsync())
                        {
                            do
                            {
                                var rows = await ReadResultSetAsync(reader);
                                if (rows.Count > 0 && rows[0].ContainsKey("DatasetName") && rows[0].Count == 1)
                                {
                                    string datasetName = rows[0]["DatasetName"]?.ToString() ?? "Unknown";
                                    if (await reader.NextResultAsync())
                                    {
                                        var datasetRows = await ReadResultSetAsync(reader);
                                        rawDatasets.Add((datasetName, datasetRows));
                                    }
                                }
                            } while (await reader.NextResultAsync());
                        }
                    }

                    // Resolve caller privilege (QM or Organizer) from OpSettings._IsPrivileged if returned by SQL
                    var settingsDataset = rawDatasets.FirstOrDefault(d => d.Name == "OpSettings");
                    if (settingsDataset.Rows != null && settingsDataset.Rows.Count > 0
                        && settingsDataset.Rows[0].TryGetValue("_IsPrivileged", out var privVal))
                    {
                        isPrivileged = !isDisplay && userId.HasValue && privVal != null && Convert.ToBoolean(privVal);
                        privilegeResolvedFromSql = true;
                        settingsDataset.Rows[0].Remove("_IsPrivileged");
                    }

                    // Fallback role lookup if SQL procedure has not yet been updated with _IsPrivileged
                    if (!privilegeResolvedFromSql && !isDisplay && userId.HasValue)
                    {
                        using var roleCmd = new SqlCommand(@"
                            SELECT CAST(ISNULL(MAX(CASE WHEN r.RoleTypeID IN (1, 2) OR r.id = 7 THEN 1 ELSE 0 END), 0) AS BIT)
                            FROM [EJ].[tblEventUser] eu
                            LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                            LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                            WHERE eu.EventID = @EventID AND eu.UserID = @UserID AND eu.ActiveFlg = 1;", conn);
                        roleCmd.Parameters.AddWithValue("@EventID", id);
                        roleCmd.Parameters.AddWithValue("@UserID", userId.Value);
                        var scalar = await roleCmd.ExecuteScalarAsync();
                        isPrivileged = scalar != null && scalar != DBNull.Value && Convert.ToBoolean(scalar);
                    }
                }

                string blobBasePrefix = _opMediaContainer != null
                    ? $"{_opMediaContainer.Uri}/{id}/"
                    : $"https://eventjoyteststorage.blob.core.windows.net/op-media/{id}/";

                PreparedQuestionOptions? activePreparedOptions = null;
                string? activeQuestionType = null;
                string? activeQuestionStatus = null;

                foreach (var (datasetName, datasetRows) in rawDatasets)
                {
                    // Handle JSON columns in OpSettings and OpEventQuestions
                    if (datasetName == "OpSettings" && datasetRows.Count > 0)
                    {
                        datasetRows[0].Remove("_IsPrivileged");
                        foreach (var key in new[] { "TopicIdsJson", "ExtraGameIdsJson" })
                        {
                            if (datasetRows[0].ContainsKey(key) && datasetRows[0][key] != null)
                            {
                                datasetRows[0][key.Replace("Json", "")] = JsonSerializer.Deserialize<JsonElement>(datasetRows[0][key]!.ToString()!);
                                datasetRows[0].Remove(key);
                            }
                        }
                        responseDict[datasetName] = datasetRows[0];
                    }
                    else if (datasetName == "OpEventQuestions" || datasetName == "OpExtraCatalog" || datasetName == "OpExtraPool")
                    {
                        var outRows = new List<Dictionary<string, object?>>(datasetRows.Count);
                        foreach (var row in datasetRows)
                        {
                            if (!isPrivileged)
                            {
                                string? status = row.TryGetValue("StatusCode", out var stVal) ? stVal?.ToString() : null;
                                if (string.Equals(status, "pending", StringComparison.OrdinalIgnoreCase))
                                {
                                    continue;
                                }
                            }

                            JsonElement? optionsArray = null;
                            JsonElement? correctsArray = null;

                            if (row.ContainsKey("OptionsJson"))
                            {
                                if (row["OptionsJson"] != null)
                                {
                                    var parsed = JsonSerializer.Deserialize<JsonElement>(row["OptionsJson"]!.ToString()!);
                                    row["Options"] = parsed;
                                    row["OptionsJson"] = parsed;
                                    optionsArray = parsed;
                                }
                                else
                                {
                                    row["Options"] = null;
                                    row["OptionsJson"] = null;
                                }
                            }

                            if (isPrivileged)
                            {
                                if (row.ContainsKey("CorrectJson"))
                                {
                                    if (row["CorrectJson"] != null)
                                    {
                                        var parsed = JsonSerializer.Deserialize<JsonElement>(row["CorrectJson"]!.ToString()!);
                                        row["Correct"] = parsed;
                                        row["CorrectJson"] = parsed;
                                        correctsArray = parsed;
                                    }
                                    else
                                    {
                                        row["Correct"] = null;
                                        row["CorrectJson"] = null;
                                    }
                                }
                            }
                            else
                            {
                                row.Remove("CorrectJson");
                                row.Remove("Correct");
                                row.Remove("IsCorrect");
                                row.Remove("Synonyms");
                            }

                            long questionId = ResolveQuestionId(row);
                            FlattenQuestionOptions(row, optionsArray, correctsArray, isPrivileged, id, questionId);

                            string? imgKey = row.ContainsKey("ImageKey") ? row["ImageKey"]?.ToString() : null;
                            if (!string.IsNullOrEmpty(imgKey))
                            {
                                row["ImageUrl"] = imgKey.StartsWith("http", StringComparison.OrdinalIgnoreCase)
                                    ? imgKey
                                    : blobBasePrefix + imgKey;
                            }
                            else
                            {
                                row["ImageUrl"] = row.ContainsKey("MediaUrl") ? row["MediaUrl"] : null;
                            }

                            string? audKey = row.ContainsKey("AudioKey") ? row["AudioKey"]?.ToString() : null;
                            if (!string.IsNullOrEmpty(audKey))
                            {
                                row["AudioUrl"] = audKey.StartsWith("http", StringComparison.OrdinalIgnoreCase)
                                    ? audKey
                                    : blobBasePrefix + audKey;
                            }
                            else
                            {
                                row["AudioUrl"] = null;
                            }

                            outRows.Add(row);
                        }
                        responseDict[datasetName] = outRows;
                    }
                    else if (datasetName == "OpLive" && datasetRows.Count > 0)
                    {
                        var liveRow = datasetRows[0];
                        string? liveOptionsRaw = liveRow.TryGetValue("_LiveOptionsJson", out var loVal) ? loVal?.ToString() : null;
                        liveRow.Remove("_LiveOptionsJson");

                        activeQuestionType = (liveRow.TryGetValue("TypeCode", out var tcVal) ? tcVal?.ToString() : null)?.Trim().ToLowerInvariant();
                        activeQuestionStatus = (liveRow.TryGetValue("QuestionStatus", out var qsVal) ? qsVal?.ToString() : null)?.Trim().ToLowerInvariant();

                        foreach (var jsonKey in new[] { "AnswersJson", "MatchesJson", "CategoriesJson", "MosaicOutTeamIdsJson" })
                        {
                            if (liveRow.ContainsKey(jsonKey))
                            {
                                var rawVal = liveRow[jsonKey]?.ToString();
                                if (!string.IsNullOrWhiteSpace(rawVal))
                                {
                                    liveRow[jsonKey.Replace("Json", "")] = JsonSerializer.Deserialize<JsonElement>(rawVal);
                                }
                                else
                                {
                                    liveRow[jsonKey.Replace("Json", "")] = Array.Empty<string>();
                                }
                                liveRow.Remove(jsonKey);
                            }
                        }

                        if (!isPrivileged)
                        {
                            liveRow.Remove("CorrectJson");
                            liveRow.Remove("Correct");
                            liveRow.Remove("IsCorrect");
                            liveRow.Remove("Synonyms");

                            if (string.Equals(activeQuestionStatus, "pending", StringComparison.OrdinalIgnoreCase))
                            {
                                ClearPendingLiveQuestionFields(liveRow);
                                activeQuestionType = null;
                            }
                            else if (activeQuestionType == "freetext" || activeQuestionType == "no_options")
                            {
                                liveRow["Answers"] = Array.Empty<string>();
                                liveRow["Matches"] = Array.Empty<string>();
                                liveRow["Categories"] = Array.Empty<string>();
                            }
                            else if (OlimpubOptionShuffler.RequiresServerShuffle(activeQuestionType) && !string.IsNullOrWhiteSpace(liveOptionsRaw))
                            {
                                long liveQuestionId = ResolveQuestionId(liveRow);
                                using var optDoc = JsonDocument.Parse(liveOptionsRaw);
                                var parsedLiveOpts = OlimpubOptionShuffler.ParseOptions(optDoc.RootElement);
                                activePreparedOptions = OlimpubOptionShuffler.PrepareNonPrivilegedOptions(
                                    parsedLiveOpts, activeQuestionType, id, liveQuestionId);

                                liveRow["Answers"] = activePreparedOptions.Answers;
                                liveRow["Matches"] = activePreparedOptions.Matches;
                                liveRow["Categories"] = activePreparedOptions.Categories;
                            }
                        }

                        if (liveRow.ContainsKey("ScreenJson"))
                        {
                            var screenJsonStr = liveRow["ScreenJson"]?.ToString();
                            liveRow.Remove("ScreenJson");
                            if (!string.IsNullOrWhiteSpace(screenJsonStr))
                            {
                                try
                                {
                                    var screenElem = JsonSerializer.Deserialize<JsonElement>(screenJsonStr);
                                    screenElem = OlimpubDisplayPayloadNormalizer.CanonicalizeElement(screenElem);
                                    if (!isPrivileged)
                                    {
                                        screenElem = SanitizeCastPayloadForNonPrivileged(
                                            screenElem, activeQuestionStatus, activeQuestionType, activePreparedOptions);
                                    }
                                    liveRow["ScreenPayload"] = screenElem;
                                    if (screenElem.ValueKind == JsonValueKind.Object)
                                    {
                                        foreach (var prop in new[] { "Teams", "Topics", "Kind", "Board", "ExtraGameId", "WinnerRoundID", "WinnerTitle", "Next" })
                                        {
                                            if (screenElem.TryGetProperty(prop, out var propVal) && !liveRow.ContainsKey(prop))
                                            {
                                                liveRow[prop] = propVal.Clone();
                                            }
                                        }
                                        if (screenElem.TryGetProperty("RoundID", out var roundIdVal)
                                            && roundIdVal.ValueKind != JsonValueKind.Null
                                            && (!liveRow.TryGetValue("RoundID", out var existingRoundId) || existingRoundId == null))
                                        {
                                            liveRow["RoundID"] = roundIdVal.Clone();
                                        }
                                    }
                                }
                                catch { }
                            }
                        }

                        responseDict[datasetName] = liveRow;
                    }
                    else if (datasetName == "DisplayCast" && datasetRows.Count > 0)
                    {
                        var row = datasetRows[0];
                        if (row.ContainsKey("PayloadJson") && row["PayloadJson"] != null)
                        {
                            var payloadElem = JsonSerializer.Deserialize<JsonElement>(row["PayloadJson"]!.ToString()!);
                            payloadElem = OlimpubDisplayPayloadNormalizer.CanonicalizeElement(payloadElem);
                            if (!isPrivileged)
                            {
                                payloadElem = SanitizeCastPayloadForNonPrivileged(
                                    payloadElem, activeQuestionStatus, activeQuestionType, activePreparedOptions);
                            }
                            row["Payload"] = payloadElem;
                            row.Remove("PayloadJson");
                        }
                        responseDict[datasetName] = row;
                    }
                    else
                    {
                        responseDict[datasetName] = datasetRows;
                    }
                }

                responseDict["ServerUtcNow"] = DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);

                var response = req.CreateResponse(System.Net.HttpStatusCode.OK);
                await response.WriteAsJsonAsync(responseDict);
                return response;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetOlimpubEvent error");
                var errRes = req.CreateResponse(System.Net.HttpStatusCode.InternalServerError);
                await errRes.WriteAsJsonAsync(new { Error = "Belső szerverhiba." });
                return errRes;
            }
        }

        [Function("GetOlimpubLeaderboard")]
        public async Task<HttpResponseData> GetLeaderboard([HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "op/leaderboard/{id}")] HttpRequestData req, long id)
        {
            int? userId = JwtValidator.ValidateTokenAndGetUserId(req, _jwtSecret);
            bool isDisplay = false;

            if (userId == null)
            {
                isDisplay = await ValidateDisplayTokenAsync(req, id);

                if (!isDisplay)
                {
                    return req.CreateResponse(System.Net.HttpStatusCode.Unauthorized);
                }
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            
            // Handle duplicate query params gracefully by taking the first one
            string rawBoard = queryDict["board"] ?? queryDict["Board"] ?? "main";
            string board = rawBoard.Split(',')[0].Trim();

            string? rawExtra = queryDict["ExtraGameId"] ?? queryDict["extraGameId"] ?? queryDict["extragameid"];
            string? extraGameId = string.IsNullOrEmpty(rawExtra) ? null : rawExtra.Split(',')[0].Trim();
            
            string? rawRound = queryDict["RoundId"] ?? queryDict["roundId"] ?? queryDict["roundid"] ?? queryDict["RoundID"];
            int? roundId = null;
            if (!string.IsNullOrEmpty(rawRound) && int.TryParse(rawRound.Split(',')[0].Trim(), out int parsedRoundId))
            {
                roundId = parsedRoundId;
            }

            try
            {
                var rows = new List<Dictionary<string, object?>>();

                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync();
                    using (var cmd = new SqlCommand("[OP].[spGetLeaderboard]", conn))
                    {
                        cmd.CommandType = System.Data.CommandType.StoredProcedure;
                        cmd.Parameters.AddWithValue("@EventID", id);
                        cmd.Parameters.AddWithValue("@Board", board);
                        cmd.Parameters.AddWithValue("@UserID", userId.HasValue ? (object)userId.Value : DBNull.Value);
                        if (!string.IsNullOrEmpty(extraGameId))
                        {
                            cmd.Parameters.AddWithValue("@ExtraGameId", extraGameId);
                        }
                        if (roundId.HasValue)
                        {
                            cmd.Parameters.AddWithValue("@RoundID", roundId.Value);
                        }

                        using (var reader = await cmd.ExecuteReaderAsync())
                        {
                            rows = await ReadResultSetAsync(reader);
                        }
                    }
                }

                var response = req.CreateResponse(System.Net.HttpStatusCode.OK);
                await response.WriteAsJsonAsync(new
                {
                    Board = board,
                    Rows = rows
                });
                return response;
            }
            catch (SqlException ex) when (ex.Number == 50050)
            {
                var errRes = req.CreateResponse(System.Net.HttpStatusCode.Forbidden);
                await errRes.WriteAsJsonAsync(new { Error = ex.Message });
                return errRes;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetOlimpubLeaderboard error");
                var errRes = req.CreateResponse(System.Net.HttpStatusCode.InternalServerError);
                await errRes.WriteAsJsonAsync(new { Error = "Belső szerverhiba." });
                return errRes;
            }
        }

        [Function("GetOlimpubQuestions")]
        public async Task<HttpResponseData> GetQuestions([HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "op/questions/{id}")] HttpRequestData req, long id)
        {
            int? userId = JwtValidator.ValidateTokenAndGetUserId(req, _jwtSecret);
            if (userId == null) return req.CreateResponse(System.Net.HttpStatusCode.Unauthorized);

            try
            {
                var rows = new List<Dictionary<string, object?>>();
                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync();
                    using (var cmd = new SqlCommand("[OP].[spGetRepositoryQuestions]", conn))
                    {
                        cmd.CommandType = System.Data.CommandType.StoredProcedure;
                        cmd.Parameters.AddWithValue("@EventID", id);
                        cmd.Parameters.AddWithValue("@UserID", userId.Value);
                        using (var reader = await cmd.ExecuteReaderAsync())
                        {
                            rows = await ReadResultSetAsync(reader);
                            
                            BlobServiceClient blobServiceClient = new BlobServiceClient(_storageConnectionString);
                            BlobContainerClient containerClient = blobServiceClient.GetBlobContainerClient("op-media");
                            
                            foreach (var row in rows)
                            {
                                string? imgKey = row.ContainsKey("ImageKey") ? row["ImageKey"]?.ToString() : null;
                                if (!string.IsNullOrEmpty(imgKey))
                                {
                                    BlobClient blobClient = containerClient.GetBlobClient($"{id}/{imgKey}");
                                    row["ImageUrl"] = blobClient.Uri.ToString();
                                }
                                else
                                {
                                    row["ImageUrl"] = null;
                                }

                                string? audKey = row.ContainsKey("AudioKey") ? row["AudioKey"]?.ToString() : null;
                                if (!string.IsNullOrEmpty(audKey))
                                {
                                    BlobClient blobClient = containerClient.GetBlobClient($"{id}/{audKey}");
                                    row["AudioUrl"] = blobClient.Uri.ToString();
                                }
                                else
                                {
                                    row["AudioUrl"] = null;
                                }
                            }
                        }
                    }
                }
                var res = req.CreateResponse(System.Net.HttpStatusCode.OK);
                await res.WriteAsJsonAsync(rows);
                return res;
            }
            catch (SqlException ex) when (ex.Number == 50060)
            {
                var errRes = req.CreateResponse(System.Net.HttpStatusCode.Forbidden);
                await errRes.WriteAsJsonAsync(new { Error = ex.Message });
                return errRes;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetOlimpubQuestions error");
                return req.CreateResponse(System.Net.HttpStatusCode.InternalServerError);
            }
        }

        [Function("GetOlimpubMasterData")]
        public async Task<HttpResponseData> GetMasterData([HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "op/master")] HttpRequestData req)
        {
            // Ezt hívja meg a wizard, JWT kell
            int? userId = JwtValidator.ValidateTokenAndGetUserId(req, _jwtSecret);
            if (userId == null) return req.CreateResponse(System.Net.HttpStatusCode.Unauthorized);

            try
            {
                var responseDict = new Dictionary<string, object?>();

                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync();
                    using (var cmd = new SqlCommand("[OP].[spGetMasterData]", conn))
                    {
                        cmd.CommandType = System.Data.CommandType.StoredProcedure;
                        using (var reader = await cmd.ExecuteReaderAsync())
                        {
                            do
                            {
                                var rows = await ReadResultSetAsync(reader);
                                if (rows.Count > 0 && rows[0].ContainsKey("DatasetName") && rows[0].Count == 1)
                                {
                                    string datasetName = rows[0]["DatasetName"]?.ToString() ?? "Unknown";
                                    if (await reader.NextResultAsync())
                                    {
                                        var datasetRows = await ReadResultSetAsync(reader);
                                          if (datasetName == "OpKabalas")
                                          {
                                              foreach (var row in datasetRows)
                                              {
                                                  if (row.ContainsKey("AssetsJson") && row["AssetsJson"] != null)
                                                  {
                                                      string jsonStr = row["AssetsJson"]?.ToString() ?? "[]";
                                                      row["Assets"] = JsonSerializer.Deserialize<JsonElement>(jsonStr);
                                                      row.Remove("AssetsJson");
                                                  }
                                                  else
                                                  {
                                                      row["Assets"] = new List<object>();
                                                  }

                                                  if (row.TryGetValue("ManifestKey", out var manifestKeyVal) && manifestKeyVal != null)
                                                  {
                                                      string trimmedKey = manifestKeyVal.ToString()?.Trim() ?? string.Empty;
                                                      row["ManifestKey"] = string.IsNullOrEmpty(trimmedKey) ? null : trimmedKey;
                                                  }
                                                  else
                                                  {
                                                      row["ManifestKey"] = null;
                                                  }
                                              }
                                          }
                                          responseDict[datasetName] = datasetRows;
                                    }
                                }
                            } while (await reader.NextResultAsync());
                        }
                    }
                }

                var res = req.CreateResponse(System.Net.HttpStatusCode.OK);
                await res.WriteAsJsonAsync(responseDict);
                return res;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetOlimpubMasterData error");
                return req.CreateResponse(System.Net.HttpStatusCode.InternalServerError);
            }
        }

        [Function("GetOlimpubMascotsConfig")]
        public async Task<HttpResponseData> GetMascotsConfig([HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "op/mascots/config")] HttpRequestData req)
        {
            int? userId = JwtValidator.ValidateTokenAndGetUserId(req, _jwtSecret);
            if (userId == null)
            {
                var unauthRes = req.CreateResponse(System.Net.HttpStatusCode.Unauthorized);
                await unauthRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = "Érvénytelen vagy lejárt bejelentkezési token!" });
                return unauthRes;
            }

            string rawBaseUrl = Environment.GetEnvironmentVariable("MascotCdnBaseUrl") ?? string.Empty;
            string baseUrl = rawBaseUrl.Trim().TrimEnd('/');

            string rawDefaultId = (Environment.GetEnvironmentVariable("MascotDefaultId") ?? string.Empty).Trim();
            string defaultManifestKey = string.IsNullOrEmpty(rawDefaultId) ? "01_Zodrobi" : rawDefaultId;

            // Ha a MascotCdnBaseUrl nincs beállítva, 503 ServiceUnavailable + a repó közös
            // { ReturnValue = -1, ReturnDescription } hiba-borítékával válaszolunk (hasonlóan a többi
            // külső szolgáltatás konfiguráció-ellenőrzéséhez a repóban), így a hiányzó app setting
            // nem rejtőzik el 200 OK mögé, a FE pedig rendezetten vissza tud esni a statikus OP kabala képekre.
            if (string.IsNullOrWhiteSpace(baseUrl))
            {
                _logger.LogWarning("GetOlimpubMascotsConfig: MascotCdnBaseUrl app setting is missing or empty.");
                var unavailableRes = req.CreateResponse(System.Net.HttpStatusCode.ServiceUnavailable);
                await unavailableRes.WriteAsJsonAsync(new
                {
                    ReturnValue = -1,
                    ReturnDescription = "A kabala CDN nincs konfigurálva (MascotCdnBaseUrl hiányzik)."
                });
                return unavailableRes;
            }

            var res = req.CreateResponse(System.Net.HttpStatusCode.OK);
            await res.WriteAsJsonAsync(new
            {
                baseUrl,
                manifestUrl = $"{baseUrl}/manifest.json",
                defaultManifestKey
            });
            return res;
        }

        private static long ResolveQuestionId(Dictionary<string, object?> row)
        {
            foreach (var key in new[] { "QuestionID", "EventQuestionID", "ActiveEventQuestionID", "id" })
            {
                if (row.TryGetValue(key, out var val) && val != null && long.TryParse(val.ToString(), out long parsed) && parsed > 0)
                {
                    return parsed;
                }
            }
            return 0;
        }

        private static void ClearPendingLiveQuestionFields(Dictionary<string, object?> liveRow)
        {
            foreach (var key in new[]
            {
                "ActiveEventQuestionID", "FocusedEventQuestionID", "EventQuestionID", "QuestionID",
                "ActiveQuestionSortIndex", "SortIndex", "QuestionStatus",
                "StartedAtUtc", "AnswerStartedAtUtc", "StoppedAtUtc",
                "Prompt", "TypeCode", "ImageKey", "ImageUrl", "AudioKey", "AudioUrl", "MediaUrl"
            })
            {
                if (liveRow.ContainsKey(key)) liveRow[key] = null;
            }
            liveRow["Answers"] = Array.Empty<string>();
            liveRow["Matches"] = Array.Empty<string>();
            liveRow["Categories"] = Array.Empty<string>();
        }

        private static JsonElement SanitizeCastPayloadForNonPrivileged(
            JsonElement payloadElem,
            string? activeQuestionStatus,
            string? activeQuestionType,
            PreparedQuestionOptions? activePreparedOptions)
        {
            if (payloadElem.ValueKind != JsonValueKind.Object) return payloadElem;

            var obj = JsonNode.Parse(payloadElem.GetRawText()) as JsonObject;
            if (obj == null) return payloadElem;

            bool showCorrectRequested = false;
            foreach (var key in new[] { "ShowCorrect", "showCorrect" })
            {
                if (obj.TryGetPropertyValue(key, out var scNode) && scNode != null)
                {
                    if (scNode is JsonValue scVal && scVal.TryGetValue<bool>(out bool b) && b)
                    {
                        showCorrectRequested = true;
                    }
                }
            }

            // Never expose solutions while the question is still active or when ShowCorrect is not explicitly true
            bool allowReveal = showCorrectRequested && !string.Equals(activeQuestionStatus, "active", StringComparison.OrdinalIgnoreCase);

            if (!allowReveal)
            {
                var keysToStrip = obj
                    .Select(kv => kv.Key)
                    .Where(k =>
                        k.Equals("Corrects", StringComparison.OrdinalIgnoreCase)
                        || k.Equals("CorrectText", StringComparison.OrdinalIgnoreCase)
                        || k.Equals("Correct", StringComparison.OrdinalIgnoreCase)
                        || k.Equals("CorrectJson", StringComparison.OrdinalIgnoreCase)
                        || k.Equals("IsCorrect", StringComparison.OrdinalIgnoreCase)
                        || k.Equals("Synonyms", StringComparison.OrdinalIgnoreCase)
                        || (k.StartsWith("IsCorrect", StringComparison.OrdinalIgnoreCase) && k.Length == 10 && char.IsDigit(k[9])))
                    .ToList();

                foreach (var k in keysToStrip)
                {
                    obj.Remove(k);
                }
            }

            string? face = null;
            if (obj.TryGetPropertyValue("Face", out var faceNode) && faceNode != null) face = faceNode.ToString();
            else if (obj.TryGetPropertyValue("face", out var faceLower) && faceLower != null) face = faceLower.ToString();
            else if (obj.TryGetPropertyValue("Screen", out var scrNode) && scrNode != null) face = scrNode.ToString();

            if (string.Equals(face, "question", StringComparison.OrdinalIgnoreCase) && !allowReveal)
            {
                if (activeQuestionType == "freetext" || activeQuestionType == "no_options")
                {
                    foreach (var k in new[] { "Options", "options", "Answers", "answers", "Matches", "matches", "Categories", "categories" })
                    {
                        if (obj.ContainsKey(k)) obj[k] = new JsonArray();
                    }
                }
                else if (activePreparedOptions != null && OlimpubOptionShuffler.RequiresServerShuffle(activeQuestionType))
                {
                    if (obj.ContainsKey("Options")) obj["Options"] = JsonSerializer.SerializeToNode(activePreparedOptions.Options);
                    if (obj.ContainsKey("options")) obj["options"] = JsonSerializer.SerializeToNode(activePreparedOptions.Options);
                    if (obj.ContainsKey("Answers")) obj["Answers"] = JsonSerializer.SerializeToNode(activePreparedOptions.Answers);
                    if (obj.ContainsKey("answers")) obj["answers"] = JsonSerializer.SerializeToNode(activePreparedOptions.Answers);
                    if (obj.ContainsKey("Matches")) obj["Matches"] = JsonSerializer.SerializeToNode(activePreparedOptions.Matches);
                    if (obj.ContainsKey("matches")) obj["matches"] = JsonSerializer.SerializeToNode(activePreparedOptions.Matches);
                    if (obj.ContainsKey("Categories")) obj["Categories"] = JsonSerializer.SerializeToNode(activePreparedOptions.Categories);
                    if (obj.ContainsKey("categories")) obj["categories"] = JsonSerializer.SerializeToNode(activePreparedOptions.Categories);
                }
            }

            using var doc = JsonDocument.Parse(obj.ToJsonString());
            return doc.RootElement.Clone();
        }

        private void FlattenQuestionOptions(
            Dictionary<string, object?> row,
            JsonElement? optionsArray,
            JsonElement? correctsArray,
            bool isPrivileged,
            long eventId,
            long questionId)
        {
            string typeCode = (row.ContainsKey("TypeCode") ? row["TypeCode"]?.ToString() : null)?.Trim().ToLowerInvariant() ?? "single";

            if (!isPrivileged)
            {
                // Remove any solution fields and never emit IsCorrect1..8, CorrectJson, Correct, or freetext Answer1
                row.Remove("CorrectJson");
                row.Remove("Correct");
                row.Remove("IsCorrect");
                row.Remove("Synonyms");
                for (int i = 1; i <= 8; i++)
                {
                    row.Remove($"IsCorrect{i}");
                    row.Remove($"Answer{i}");
                    row.Remove($"Match{i}");
                }

                if (typeCode == "freetext" || typeCode == "no_options")
                {
                    row["Options"] = null;
                    row["OptionsJson"] = null;
                    row["Answers"] = new List<string>();
                    row["Matches"] = new List<string>();
                    row["Categories"] = new List<string>();
                    return;
                }

                var rawOptions = optionsArray.HasValue && optionsArray.Value.ValueKind == JsonValueKind.Array
                    ? OlimpubOptionShuffler.ParseOptions(optionsArray.Value)
                    : new List<QuestionOptionItem>();

                var prepared = OlimpubOptionShuffler.PrepareNonPrivilegedOptions(rawOptions, typeCode, eventId, questionId);

                var preparedElement = JsonSerializer.SerializeToElement(prepared.Options);
                row["Options"] = preparedElement;
                row["OptionsJson"] = preparedElement;

                for (int i = 0; i < prepared.Answers.Count && i < 8; i++)
                {
                    row[$"Answer{i + 1}"] = prepared.Answers[i];
                }
                for (int i = 0; i < prepared.Matches.Count && i < 8; i++)
                {
                    row[$"Match{i + 1}"] = prepared.Matches[i];
                }

                row["Answers"] = prepared.Answers;
                row["Matches"] = prepared.Matches;
                row["Categories"] = prepared.Categories;
                return;
            }

            // Privileged (QM / Organizer): preserve full solution fields and canonical DB SortIndex order
            bool hasCorrects = correctsArray.HasValue && correctsArray.Value.ValueKind == JsonValueKind.Array;

            for (int i = 1; i <= 8; i++)
            {
                row[$"Answer{i}"] = null;
                row[$"Match{i}"] = null;
                row[$"IsCorrect{i}"] = false;
            }

            var answersList = new List<string>();
            var matchesList = new List<string>();
            var categoriesList = new List<string>();
            var optionIdToSlot = new Dictionary<int, int>();

            if (optionsArray.HasValue && optionsArray.Value.ValueKind == JsonValueKind.Array)
            {
                foreach (var opt in optionsArray.Value.EnumerateArray())
                {
                    if (opt.TryGetProperty("SortIndex", out var idxProp) && opt.TryGetProperty("ListType", out var listTypeProp) && opt.TryGetProperty("Value", out var valProp))
                    {
                        int idx = idxProp.GetInt32();
                        string type = listTypeProp.GetString() ?? "";
                        string val = valProp.GetString() ?? "";

                        if (opt.TryGetProperty("id", out var idProp) && idProp.TryGetInt32(out int optId))
                        {
                            if (type == "left" || type == "options")
                            {
                                optionIdToSlot[optId] = idx;
                            }
                        }

                        if (idx >= 1 && idx <= 8)
                        {
                            if (type == "left" || type == "options")
                            {
                                row[$"Answer{idx}"] = val;
                                answersList.Add(val);
                            }
                            else if (type == "right")
                            {
                                row[$"Match{idx}"] = val;
                                matchesList.Add(val);
                                if (typeCode == "category" && !string.IsNullOrWhiteSpace(val) && !categoriesList.Contains(val))
                                {
                                    categoriesList.Add(val);
                                }
                            }
                        }
                    }
                }
            }

            if (hasCorrects)
            {
                foreach (var corr in correctsArray!.Value.EnumerateArray())
                {
                    if ((typeCode == "freetext" || typeCode == "no_options") && corr.TryGetProperty("TextValue", out var tvProp) && tvProp.ValueKind == JsonValueKind.String)
                    {
                        string? tv = tvProp.GetString();
                        if (!string.IsNullOrWhiteSpace(tv))
                        {
                            row["Answer1"] = tv;
                            if (answersList.Count == 0) answersList.Add(tv);
                        }
                    }

                    if (corr.TryGetProperty("SortIndex", out var idxProp) && idxProp.ValueKind == JsonValueKind.Number && idxProp.TryGetInt32(out int idx))
                    {
                        if (idx >= 1 && idx <= 8)
                        {
                            row[$"IsCorrect{idx}"] = true;
                        }
                    }
                    else if (corr.TryGetProperty("OptionID", out var optIdProp) && optIdProp.ValueKind == JsonValueKind.Number && optIdProp.TryGetInt32(out int optId))
                    {
                        if (optionIdToSlot.TryGetValue(optId, out int slotIdx) && slotIdx >= 1 && slotIdx <= 8)
                        {
                            row[$"IsCorrect{slotIdx}"] = true;
                        }
                    }
                }
            }

            row["Answers"] = answersList;
            row["Matches"] = matchesList;
            row["Categories"] = categoriesList;
        }
    }
}
