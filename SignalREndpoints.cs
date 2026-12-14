using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace EventJoy.Api
{
    public class SignalREndpoints
    {
        private static readonly Regex RoleGroupRegex = new Regex(
            @"^event_(\d+)_(display|organizer|gamemaster|contributor|gamer|participant)$",
            RegexOptions.Compiled);

        private static readonly Regex UserGroupRegex = new Regex(
            @"^event_(\d+)_user_(\d+)$",
            RegexOptions.Compiled);

        private static readonly HashSet<string> OrganizerRoleCodes = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "organizer", "host", "owner"
        };

        private static readonly HashSet<string> OrganizerRoleNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "Organizer", "Szervező", "Házigazda", "Tulajdonos"
        };

        private static readonly HashSet<string> ContributorRoleCodes = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "contributor", "staff", "game_master"
        };

        private static readonly HashSet<string> ContributorRoleNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "Közreműködő", "Munkatárs", "Contributor", "Játékmester", "Game Master", "Gamemaster"
        };

        private static readonly HashSet<string> GameMasterRoleCodes = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "game_master", "gamemaster", "quizmaster", "qm", "staff", "dj"
        };

        private static readonly HashSet<string> GameMasterRoleNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            "Játékmester", "Kvízmester", "Kérdésmester", "Game Master", "Gamemaster", "Quizmaster", "Munkatárs", "DJ"
        };

        private readonly ILogger _logger;
        private readonly string _sqlConnectionString;
        private readonly string _jwtSecret;
        private readonly Azure.Messaging.ServiceBus.ServiceBusClient? _serviceBusClient;

        private sealed class EventUserAuthorization
        {
            public bool HasMembership { get; set; }
            public bool IsOrganizer { get; set; }
            public bool IsGameMaster { get; set; }
            public bool IsContributor { get; set; }
            public HashSet<long> EventUserIds { get; } = new HashSet<long>();
        }

        private sealed class ParsedGroup
        {
            public string RawName { get; init; } = string.Empty;
            public long EventId { get; init; }
            public string Kind { get; init; } = string.Empty;
            public long? EventUserId { get; init; }
        }

        private static async Task<HttpResponseData> CreateJsonResponseAsync(HttpRequestData req, HttpStatusCode statusCode, object payload)
        {
            var response = req.CreateResponse(statusCode);
            await response.WriteAsJsonAsync(payload);
            return response;
        }

        private static bool TryParseGroup(string groupName, out ParsedGroup parsed)
        {
            parsed = default!;

            var roleMatch = RoleGroupRegex.Match(groupName);
            if (roleMatch.Success)
            {
                if (!long.TryParse(roleMatch.Groups[1].Value, out long eventId) || eventId <= 0)
                {
                    return false;
                }

                parsed = new ParsedGroup
                {
                    RawName = groupName,
                    EventId = eventId,
                    Kind = roleMatch.Groups[2].Value
                };
                return true;
            }

            var userMatch = UserGroupRegex.Match(groupName);
            if (userMatch.Success)
            {
                if (!long.TryParse(userMatch.Groups[1].Value, out long eventId) || eventId <= 0)
                {
                    return false;
                }
                if (!long.TryParse(userMatch.Groups[2].Value, out long eventUserId) || eventUserId <= 0)
                {
                    return false;
                }

                parsed = new ParsedGroup
                {
                    RawName = groupName,
                    EventId = eventId,
                    Kind = "user",
                    EventUserId = eventUserId
                };
                return true;
            }

            return false;
        }

        private static async Task<EventUserAuthorization> LoadEventUserAuthorizationAsync(SqlConnection conn, long eventId, int userId)
        {
            var auth = new EventUserAuthorization();

            using var cmd = new SqlCommand(@"
                SELECT
                    eu.id AS EventUserID,
                    r.id AS RoleID,
                    r.RoleTypeID,
                    r.Code AS RoleCode,
                    r.RoleName
                FROM [EJ].[tblEventUser] eu
                LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                WHERE eu.EventID = @EventID
                  AND eu.UserID = @UserID
                  AND eu.ActiveFlg = 1", conn);

            cmd.Parameters.AddWithValue("@EventID", eventId);
            cmd.Parameters.AddWithValue("@UserID", userId);

            using var reader = await cmd.ExecuteReaderAsync();
            while (await reader.ReadAsync())
            {
                auth.HasMembership = true;

                if (!reader.IsDBNull(0))
                {
                    auth.EventUserIds.Add(Convert.ToInt64(reader.GetValue(0)));
                }

                long? roleId = reader.IsDBNull(1) ? (long?)null : Convert.ToInt64(reader.GetValue(1));
                long? roleTypeId = reader.IsDBNull(2) ? (long?)null : Convert.ToInt64(reader.GetValue(2));
                string roleCode = reader.IsDBNull(3) ? string.Empty : (reader.GetString(3) ?? string.Empty).Trim();
                string roleName = reader.IsDBNull(4) ? string.Empty : (reader.GetString(4) ?? string.Empty).Trim();

                if (roleTypeId == 1 || OrganizerRoleCodes.Contains(roleCode) || OrganizerRoleNames.Contains(roleName))
                {
                    auth.IsOrganizer = true;
                }

                if (roleTypeId == 2 || ContributorRoleCodes.Contains(roleCode) || ContributorRoleNames.Contains(roleName))
                {
                    auth.IsContributor = true;
                }

                if (roleId == 7 || roleTypeId == 2 || GameMasterRoleCodes.Contains(roleCode) || GameMasterRoleNames.Contains(roleName))
                {
                    auth.IsGameMaster = true;
                }
            }

            return auth;
        }

        private static async Task<bool> IsOlimpubEventAsync(SqlConnection conn, long eventId)
        {
            using var cmd = new SqlCommand(@"
                SELECT TOP 1 CAST(CASE WHEN ISNULL(et.OPFlg, 0) = 1 THEN 1 ELSE 0 END AS BIT)
                FROM [EJ].[tblEvent] e
                JOIN [EJ].[tblEventType] et ON e.EventTypeID = et.id
                WHERE e.id = @EventID;", conn);

            cmd.Parameters.AddWithValue("@EventID", eventId);
            var scalar = await cmd.ExecuteScalarAsync();
            return scalar != null && scalar != DBNull.Value && Convert.ToBoolean(scalar);
        }

        public SignalREndpoints(
            ILoggerFactory loggerFactory,
            Microsoft.Extensions.Configuration.IConfiguration configuration,
            IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<SignalREndpoints>();
            _sqlConnectionString = configuration["SqlConnectionString"] ?? string.Empty;
            _jwtSecret = configuration["JwtSecret"] ?? string.Empty;
            _serviceBusClient = serviceProvider.GetService<Azure.Messaging.ServiceBus.ServiceBusClient>();
        }

        [Function("negotiate")]
        public async Task<HttpResponseData> Negotiate(
            [HttpTrigger(AuthorizationLevel.Anonymous, "post")] HttpRequestData req,
            [SignalRConnectionInfoInput(HubName = "eventHub", ConnectionStringSetting = "AzureSignalRConnectionString")] string connectionInfo)
        {
            _logger.LogInformation("SignalR negotiate requested.");
            
            var response = req.CreateResponse(HttpStatusCode.OK);
            response.Headers.Add("Content-Type", "application/json");
            await response.WriteStringAsync(connectionInfo);
            
            return response;
        }

        public class JoinGroupRequest
        {
            public string ConnectionId { get; set; } = string.Empty;
            public List<string> GroupNames { get; set; } = new List<string>();
        }

        public class SignalRJoinOutput
        {
            [SignalROutput(HubName = "eventHub", ConnectionStringSetting = "AzureSignalRConnectionString")]
            public SignalRGroupAction[] Actions { get; set; } = Array.Empty<SignalRGroupAction>();

            [HttpResult]
            public HttpResponseData HttpResponse { get; set; } = default!;
        }

        [Function("joinGroup")]
        public async Task<SignalRJoinOutput> JoinGroup(
            [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "signalr/join")] HttpRequestData req)
        {
            _logger.LogInformation("SignalR joinGroup requested.");
            var body = await new System.IO.StreamReader(req.Body).ReadToEndAsync();
            JoinGroupRequest? payload;
            try
            {
                payload = JsonSerializer.Deserialize<JoinGroupRequest>(body, new JsonSerializerOptions { PropertyNameCaseInsensitive = true });
            }
            catch (JsonException)
            {
                _logger.LogWarning("Malformed JSON in joinGroup payload.");
                return new SignalRJoinOutput
                {
                    HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.BadRequest, new
                    {
                        ReturnValue = -1,
                        ReturnDescription = "Érvénytelen JSON kérés."
                    })
                };
            }

            if (payload == null || string.IsNullOrWhiteSpace(payload.ConnectionId) || payload.GroupNames == null || payload.GroupNames.Count == 0)
            {
                _logger.LogWarning("Invalid joinGroup payload.");
                return new SignalRJoinOutput
                {
                    HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.BadRequest, new
                    {
                        ReturnValue = -1,
                        ReturnDescription = "Érvénytelen kérés: connectionId és legalább egy csoportnév kötelező."
                    })
                };
            }

            var requestedGroups = new List<string>();
            var seenGroups = new HashSet<string>(StringComparer.Ordinal);
            foreach (var rawGroup in payload.GroupNames)
            {
                if (string.IsNullOrWhiteSpace(rawGroup))
                {
                    return new SignalRJoinOutput
                    {
                        HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.BadRequest, new
                        {
                            ReturnValue = -1,
                            ReturnDescription = "Érvénytelen kérés: üres csoportnév nem megengedett."
                        })
                    };
                }

                var trimmed = rawGroup.Trim();
                if (seenGroups.Add(trimmed))
                {
                    requestedGroups.Add(trimmed);
                }
            }

            int? userId = JwtValidator.ValidateTokenAndGetUserId(req, _jwtSecret);

            // 1. Try Display Token (from X-Pta-Display-Token header or Authorization: Bearer <DisplayToken>)
            string? displayToken = null;
            if (req.Headers.TryGetValues("X-Pta-Display-Token", out var headerValues))
            {
                displayToken = headerValues.FirstOrDefault()?.Trim();
            }
            else if (userId == null && req.Headers.TryGetValues("Authorization", out var authValues))
            {
                var authHeader = authValues.FirstOrDefault();
                if (!string.IsNullOrEmpty(authHeader) && authHeader.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
                {
                    displayToken = authHeader.Substring("Bearer ".Length).Trim();
                }
            }

            long? authorizedDisplayEventId = null;
            int? authorizedDisplayId = null;
            if (!string.IsNullOrEmpty(displayToken))
            {
                using (var connToken = new SqlConnection(_sqlConnectionString))
                {
                    await connToken.OpenAsync();
                    using var tokenCmd = new SqlCommand(@"
                        SELECT id, EventID
                        FROM [PTA].[tblEventDisplayToken]
                        WHERE Token = @Token
                          AND ActiveFlg = 1
                          AND TokenActiveFlg = 1
                          AND ExpiresAtUtc > SYSUTCDATETIME()", connToken);
                    tokenCmd.Parameters.AddWithValue("@Token", displayToken);
                    using (var r = await tokenCmd.ExecuteReaderAsync())
                    {
                        if (await r.ReadAsync())
                        {
                            authorizedDisplayId = Convert.ToInt32(r.GetValue(0));
                            authorizedDisplayEventId = Convert.ToInt64(r.GetValue(1));
                        }
                    }
                }
            }

            // 1b. Try Afterparty Guest Token (X-Ap-Guest-Token header, Authorization: Bearer <guest-token>, or ?guestToken=)
            AfterpartyGuestIdentity? authorizedGuest = null;
            string? rawGuestToken = AfterpartyGuestAuth.ExtractGuestToken(req, allowBearerFallback: userId == null && !authorizedDisplayEventId.HasValue);
            if (!string.IsNullOrEmpty(rawGuestToken) && rawGuestToken.Length <= 128)
            {
                try
                {
                    using var connGuest = new SqlConnection(_sqlConnectionString);
                    await connGuest.OpenAsync();
                    authorizedGuest = await AfterpartyGuestAuth.ValidateGuestTokenAsync(connGuest, rawGuestToken);
                }
                catch (Exception ex)
                {
                    _logger.LogWarning(ex, "Failed to validate Afterparty guest token in SignalR joinGroup.");
                }
            }

            if (userId == null && !authorizedDisplayEventId.HasValue && authorizedGuest == null)
            {
                _logger.LogWarning("Unauthorized joinGroup request (no valid JWT, display token, or AP guest token).");
                return new SignalRJoinOutput
                {
                    HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.Unauthorized, new
                    {
                        ReturnValue = -1,
                        ReturnDescription = "Érvénytelen vagy lejárt hitelesítési token."
                    })
                };
            }

            // 2. Parse every requested group name strictly
            var parsedGroups = new List<ParsedGroup>(requestedGroups.Count);
            foreach (var group in requestedGroups)
            {
                if (!TryParseGroup(group, out var parsed))
                {
                    _logger.LogWarning($"Rejected unknown/malformed SignalR group '{group}' for UserID={userId?.ToString() ?? "display"}.");
                    return new SignalRJoinOutput
                    {
                        HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.Forbidden, new
                        {
                            ReturnValue = -1,
                            ReturnDescription = $"Jogosulatlan vagy érvénytelen SignalR csoportnév: {group}"
                        })
                    };
                }
                parsedGroups.Add(parsed);
            }

            // 3. Authorize every requested group (all-or-nothing: any unauthorized group -> 403 Forbidden)
            var gamerEventIds = new HashSet<long>();
            var displayEventIds = new HashSet<long>();

            if (userId == null && authorizedDisplayEventId.HasValue)
            {
                // Display-token-only connection: strictly limited to its own event_{id}_display group
                foreach (var parsed in parsedGroups)
                {
                    if (parsed.Kind != "display" || authorizedDisplayEventId.Value != parsed.EventId)
                    {
                        _logger.LogWarning($"Display token (EventID={authorizedDisplayEventId}) tried to join restricted group '{parsed.RawName}'.");
                        return new SignalRJoinOutput
                        {
                            HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.Forbidden, new
                            {
                                ReturnValue = -1,
                                ReturnDescription = "Display tokennel kizárólag a saját esemény kivetítő csoportjához lehet csatlakozni."
                            })
                        };
                    }

                    displayEventIds.Add(parsed.EventId);
                }
            }
            else if (userId == null && authorizedGuest != null)
            {
                // Afterparty guest-token-only connection: strictly limited to its own event_{id}_participant group
                foreach (var parsed in parsedGroups)
                {
                    if (parsed.Kind != "participant" || authorizedGuest.EventId != parsed.EventId)
                    {
                        _logger.LogWarning($"AP Guest token (GuestId={authorizedGuest.GuestId}, EventID={authorizedGuest.EventId}) tried to join restricted group '{parsed.RawName}'.");
                        return new SignalRJoinOutput
                        {
                            HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.Forbidden, new
                            {
                                ReturnValue = -1,
                                ReturnDescription = "Vendég-tokennel kizárólag a saját esemény résztvevői csoportjához lehet csatlakozni."
                            })
                        };
                    }
                }
            }
            else
            {
                var authByEvent = new Dictionary<long, EventUserAuthorization>();
                using (var connAuth = new SqlConnection(_sqlConnectionString))
                {
                    await connAuth.OpenAsync();

                    foreach (var parsed in parsedGroups)
                    {
                        bool allowed;
                        if (parsed.Kind == "display" && authorizedDisplayEventId.HasValue && authorizedDisplayEventId.Value == parsed.EventId)
                        {
                            allowed = true;
                        }
                        else if (parsed.Kind == "participant" && authorizedGuest != null && authorizedGuest.EventId == parsed.EventId)
                        {
                            allowed = true;
                        }
                        else
                        {
                            if (!authByEvent.TryGetValue(parsed.EventId, out var auth))
                            {
                                auth = await LoadEventUserAuthorizationAsync(connAuth, parsed.EventId, userId!.Value);
                                authByEvent[parsed.EventId] = auth;
                            }

                            allowed = parsed.Kind switch
                            {
                                "display" => auth.IsOrganizer || auth.IsGameMaster,
                                "organizer" => auth.IsOrganizer,
                                "gamemaster" => auth.IsGameMaster || auth.IsOrganizer,
                                "contributor" => auth.IsContributor,
                                "gamer" => auth.HasMembership,
                                "participant" => auth.HasMembership,
                                "user" => parsed.EventUserId.HasValue && auth.EventUserIds.Contains(parsed.EventUserId.Value),
                                _ => false
                            };
                        }

                        if (!allowed)
                        {
                            _logger.LogWarning($"UserID={userId} denied SignalR group '{parsed.RawName}' (EventID={parsed.EventId}).");
                            return new SignalRJoinOutput
                            {
                                HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.Forbidden, new
                                {
                                    ReturnValue = -1,
                                    ReturnDescription = $"Nincs jogosultságod a következő SignalR csoporthoz való csatlakozáshoz: {parsed.RawName}"
                                })
                            };
                        }

                        if (parsed.Kind == "gamer")
                        {
                            gamerEventIds.Add(parsed.EventId);
                        }
                        else if (parsed.Kind == "display")
                        {
                            displayEventIds.Add(parsed.EventId);
                        }
                    }
                }
            }

            // 4. Resolve OPFlg (Olimpub) per distinct EventID before any OP-specific side-effects
            long primaryEventId = parsedGroups[0].EventId;
            long? resolvedStateVersion = null;
            var isOlimpubByEvent = new Dictionary<long, bool>();

            try
            {
                using var connEventType = new SqlConnection(_sqlConnectionString);
                await connEventType.OpenAsync();
                foreach (var eventId in parsedGroups.Select(p => p.EventId).Distinct())
                {
                    isOlimpubByEvent[eventId] = await IsOlimpubEventAsync(connEventType, eventId);
                }
            }
            catch (Exception ex)
            {
                _logger.LogWarning(ex, "Failed to resolve OPFlg for SignalR join events; skipping OP-specific side-effects.");
            }

            // Update Olimpub player presence (LastSeenUtc) and track connection when joining event_{id}_gamer (OPFlg = 1 only)
            if (userId.HasValue && gamerEventIds.Count > 0)
            {
                foreach (var gamerEventId in gamerEventIds)
                {
                    if (!isOlimpubByEvent.TryGetValue(gamerEventId, out bool isOpEvent) || !isOpEvent)
                    {
                        continue;
                    }

                    try
                    {
                        long? eventUserId = null;
                        int? teamId = null;
                        bool wasOnline = true;
                        long stateVersion = 0;
                        var otherConnIds = new List<string>();

                        using (var connPresence = new Microsoft.Data.SqlClient.SqlConnection(_sqlConnectionString))
                        {
                            await connPresence.OpenAsync();
                            const string presenceSql = @"
DECLARE @Now DATETIME2 = SYSUTCDATETIME();
DECLARE @EventUserID BIGINT = NULL;
DECLARE @TeamID INT = NULL;
DECLARE @WasOnline BIT = 0;
DECLARE @StateVersion BIGINT = 0;

SELECT TOP 1 @EventUserID = eu.id
FROM [EJ].[tblEventUser] eu
WHERE eu.EventID = @EventID AND eu.UserID = @UserID AND eu.ActiveFlg = 1;

SELECT TOP 1
    @TeamID = tm.TeamID,
    @WasOnline = CASE WHEN tm.LastSeenUtc IS NOT NULL AND tm.LastSeenUtc >= DATEADD(MINUTE, -3, @Now) THEN 1 ELSE 0 END
FROM [OP].[tblTeamMember] tm
JOIN [OP].[tblTeam] t ON tm.TeamID = t.id
WHERE t.EventID = @EventID AND tm.EventUserID = @EventUserID AND tm.ActiveFlg = 1 AND t.ActiveFlg = 1;

IF @EventUserID IS NOT NULL AND @TeamID IS NOT NULL
BEGIN
    UPDATE [OP].[tblTeamMember]
    SET LastSeenUtc = @Now
    WHERE TeamID = @TeamID AND EventUserID = @EventUserID AND ActiveFlg = 1
      AND (LastSeenUtc IS NULL OR LastSeenUtc < DATEADD(SECOND, -60, @Now));
END

IF @EventUserID IS NOT NULL AND OBJECT_ID('[OP].[tblClientConnection]', 'U') IS NOT NULL
BEGIN
    IF EXISTS (SELECT 1 FROM [OP].[tblClientConnection] WHERE EventID = @EventID AND ConnectionId = @ConnectionId AND RoleGroup = 'gamer')
    BEGIN
        UPDATE [OP].[tblClientConnection]
        SET UserID = @UserID, EventUserID = @EventUserID, LastSeenUtc = @Now, ActiveFlg = 1
        WHERE EventID = @EventID AND ConnectionId = @ConnectionId AND RoleGroup = 'gamer';
    END
    ELSE
    BEGIN
        INSERT INTO [OP].[tblClientConnection] (EventID, ConnectionId, RoleGroup, UserID, EventUserID, ConnectedAtUtc, LastSeenUtc, ActiveFlg)
        VALUES (@EventID, @ConnectionId, 'gamer', @UserID, @EventUserID, @Now, @Now, 1);
    END
END

SELECT @StateVersion = ISNULL(StateVersion, 0) FROM [OP].[tblEventSettings] WHERE EventID = @EventID;
SELECT @EventUserID AS EventUserID, @TeamID AS TeamID, @WasOnline AS WasOnline, ISNULL(@StateVersion, 0) AS StateVersion;

IF @EventUserID IS NOT NULL AND OBJECT_ID('[OP].[tblClientConnection]', 'U') IS NOT NULL
BEGIN
    SELECT ConnectionId
    FROM [OP].[tblClientConnection]
    WHERE EventID = @EventID AND RoleGroup = 'gamer' AND EventUserID = @EventUserID AND ActiveFlg = 1 AND ConnectionId != @ConnectionId;
END";

                            using (var presenceCmd = new Microsoft.Data.SqlClient.SqlCommand(presenceSql, connPresence))
                            {
                                presenceCmd.Parameters.AddWithValue("@EventID", gamerEventId);
                                presenceCmd.Parameters.AddWithValue("@UserID", userId.Value);
                                presenceCmd.Parameters.AddWithValue("@ConnectionId", payload.ConnectionId);

                                using (var reader = await presenceCmd.ExecuteReaderAsync())
                                {
                                    if (await reader.ReadAsync())
                                    {
                                        if (!reader.IsDBNull(0)) eventUserId = Convert.ToInt64(reader.GetValue(0));
                                        if (!reader.IsDBNull(1)) teamId = Convert.ToInt32(reader.GetValue(1));
                                        if (!reader.IsDBNull(2)) wasOnline = Convert.ToBoolean(reader.GetValue(2));
                                        if (!reader.IsDBNull(3)) stateVersion = Convert.ToInt64(reader.GetValue(3));
                                        if (gamerEventId == primaryEventId)
                                        {
                                            resolvedStateVersion = stateVersion;
                                        }
                                    }
                                    if (await reader.NextResultAsync())
                                    {
                                        while (await reader.ReadAsync())
                                        {
                                            if (!reader.IsDBNull(0)) otherConnIds.Add(reader.GetString(0));
                                        }
                                    }
                                }
                            }

                            if (otherConnIds.Count > 0)
                            {
                                var checks = await Task.WhenAll(otherConnIds.Select(async cid => (cid, alive: await SignalRManagementHelper.IsConnectionAliveAsync(cid))));
                                var deadIds = checks.Where(x => !x.alive).Select(x => x.cid).ToList();
                                if (deadIds.Count > 0)
                                {
                                    foreach (var deadId in deadIds)
                                    {
                                        using var delCmd = new Microsoft.Data.SqlClient.SqlCommand("UPDATE [OP].[tblClientConnection] SET ActiveFlg = 0 WHERE EventID = @EventID AND ConnectionId = @ConnectionId", connPresence);
                                        delCmd.Parameters.AddWithValue("@EventID", gamerEventId);
                                        delCmd.Parameters.AddWithValue("@ConnectionId", deadId);
                                        await delCmd.ExecuteNonQueryAsync();
                                    }
                                }
                            }
                        }

                        // Emit Op.Presence ping only on state transition (offline -> online)
                        if (eventUserId.HasValue && teamId.HasValue && !wasOnline && _serviceBusClient != null)
                        {
                            await using var sender = _serviceBusClient.CreateSender(Environment.GetEnvironmentVariable("CommunicationTopic") ?? "communication");
                            var presencePayload = new
                            {
                                Action = "Op.Presence",
                                EventID = gamerEventId,
                                EventUserID = eventUserId.Value,
                                TeamID = teamId.Value,
                                Online = true,
                                StateVersion = stateVersion,
                                Payload = new
                                {
                                    EventUserID = eventUserId.Value,
                                    TeamID = teamId.Value,
                                    Online = true,
                                    StateVersion = stateVersion
                                }
                            };

                            var targetGroups = new[]
                            {
                                $"event_{gamerEventId}_organizer",
                                $"event_{gamerEventId}_gamemaster",
                                $"event_{gamerEventId}_display"
                            };

                            var messages = new List<Azure.Messaging.ServiceBus.ServiceBusMessage>();
                            foreach (var tg in targetGroups)
                            {
                                var sbPayload = new
                                {
                                    TargetGroup = tg,
                                    EventName = "Op.Presence",
                                    PayloadJson = presencePayload
                                };
                                var sbMsg = new Azure.Messaging.ServiceBus.ServiceBusMessage(System.Text.Json.JsonSerializer.Serialize(sbPayload))
                                {
                                    MessageId = Guid.NewGuid().ToString()
                                };
                                sbMsg.ApplicationProperties["channel"] = "signalr";
                                messages.Add(sbMsg);
                            }

                            await sender.SendMessagesAsync(messages);
                            _logger.LogInformation($"Published Op.Presence (online=true) for EventUserID={eventUserId.Value}, TeamID={teamId.Value} on EventID={gamerEventId}.");
                        }

                        await SignalRManagementHelper.TryPublishConnectionsChangedAsync(_serviceBusClient, gamerEventId, stateVersion);
                    }
                    catch (Exception ex)
                    {
                        _logger.LogWarning(ex, $"Failed to update Olimpub presence for EventID={gamerEventId}, UserID={userId.Value}.");
                    }
                }
            }

            // Track display connections when joining event_{id}_display (OP tables & pings only for OPFlg = 1)
            if (displayEventIds.Count > 0)
            {
                foreach (var dispEventId in displayEventIds)
                {
                    bool isOpEvent = isOlimpubByEvent.TryGetValue(dispEventId, out bool opFlag) && opFlag;
                    string displayModule = isOpEvent ? "op" : "pta";
                    int? matchedDisplayId = (authorizedDisplayId.HasValue && authorizedDisplayEventId.HasValue && authorizedDisplayEventId.Value == dispEventId)
                        ? authorizedDisplayId.Value
                        : (int?)null;

                    try
                    {
                        var otherDispConns = new List<string>();
                        long stateVersion = 0;

                        using (var connDisp = new Microsoft.Data.SqlClient.SqlConnection(_sqlConnectionString))
                        {
                            await connDisp.OpenAsync();
                            const string dispSql = @"
DECLARE @Now DATETIME2 = SYSUTCDATETIME();
DECLARE @ResolvedDisplayID INT = @DisplayID;
DECLARE @StateVersion BIGINT = 0;

IF @ResolvedDisplayID IS NOT NULL
BEGIN
    UPDATE [PTA].[tblEventDisplayToken]
    SET ConnectedAtUtc = COALESCE(ConnectedAtUtc, @Now),
        LastSeenUtc = @Now,
        Label = COALESCE(Label, N'Kijelző ' + CAST(id AS NVARCHAR(20)))
    WHERE id = @ResolvedDisplayID;
END
ELSE IF @UserID IS NOT NULL
BEGIN
    DECLARE @JwtTokenKey NVARCHAR(80) = N'jwt_user_' + CAST(@UserID AS NVARCHAR(30));
    SELECT TOP 1 @ResolvedDisplayID = id
    FROM [PTA].[tblEventDisplayToken]
    WHERE EventID = @EventID AND Module = @DisplayModule AND Token = @JwtTokenKey
    ORDER BY id DESC;

    IF @ResolvedDisplayID IS NULL
    BEGIN
        INSERT INTO [PTA].[tblEventDisplayToken] (EventID, Module, Pin, Token, ExpiresAtUtc, ActiveFlg, TokenActiveFlg, ConnectedAtUtc, LastSeenUtc)
        VALUES (@EventID, @DisplayModule, 'JWT', @JwtTokenKey, DATEADD(hour, 24, SYSUTCDATETIME()), 1, 1, @Now, @Now);
        SET @ResolvedDisplayID = SCOPE_IDENTITY();
        UPDATE [PTA].[tblEventDisplayToken] SET Label = N'Kijelző ' + CAST(@ResolvedDisplayID AS NVARCHAR(20)) WHERE id = @ResolvedDisplayID;
    END
    ELSE
    BEGIN
        UPDATE [PTA].[tblEventDisplayToken]
        SET ActiveFlg = 1, TokenActiveFlg = 1, ConnectedAtUtc = COALESCE(ConnectedAtUtc, @Now), LastSeenUtc = @Now
        WHERE id = @ResolvedDisplayID;
    END
END

IF @IsOP = 1 AND @ResolvedDisplayID IS NOT NULL AND OBJECT_ID('[OP].[tblClientConnection]', 'U') IS NOT NULL
BEGIN
    IF EXISTS (SELECT 1 FROM [OP].[tblClientConnection] WHERE EventID = @EventID AND ConnectionId = @ConnectionId AND RoleGroup = 'display')
    BEGIN
        UPDATE [OP].[tblClientConnection]
        SET UserID = @UserID, DisplayID = @ResolvedDisplayID, LastSeenUtc = @Now, ActiveFlg = 1
        WHERE EventID = @EventID AND ConnectionId = @ConnectionId AND RoleGroup = 'display';
    END
    ELSE
    BEGIN
        INSERT INTO [OP].[tblClientConnection] (EventID, ConnectionId, RoleGroup, UserID, DisplayID, ConnectedAtUtc, LastSeenUtc, ActiveFlg)
        VALUES (@EventID, @ConnectionId, 'display', @UserID, @ResolvedDisplayID, @Now, @Now, 1);
    END
END

IF @IsOP = 1
BEGIN
    SELECT @StateVersion = ISNULL(StateVersion, 0) FROM [OP].[tblEventSettings] WHERE EventID = @EventID;
END
SELECT @StateVersion AS StateVersion;

IF @IsOP = 1 AND @ResolvedDisplayID IS NOT NULL AND OBJECT_ID('[OP].[tblClientConnection]', 'U') IS NOT NULL
BEGIN
    SELECT ConnectionId
    FROM [OP].[tblClientConnection]
    WHERE EventID = @EventID AND RoleGroup = 'display' AND DisplayID = @ResolvedDisplayID AND ActiveFlg = 1 AND ConnectionId != @ConnectionId;
END";

                            using (var dispCmd = new Microsoft.Data.SqlClient.SqlCommand(dispSql, connDisp))
                            {
                                dispCmd.Parameters.AddWithValue("@EventID", dispEventId);
                                dispCmd.Parameters.AddWithValue("@DisplayID", matchedDisplayId.HasValue ? (object)matchedDisplayId.Value : DBNull.Value);
                                dispCmd.Parameters.AddWithValue("@UserID", userId.HasValue ? (object)userId.Value : DBNull.Value);
                                dispCmd.Parameters.AddWithValue("@ConnectionId", payload.ConnectionId);
                                dispCmd.Parameters.AddWithValue("@DisplayModule", displayModule);
                                dispCmd.Parameters.AddWithValue("@IsOP", isOpEvent ? 1 : 0);

                                using (var r = await dispCmd.ExecuteReaderAsync())
                                {
                                    if (await r.ReadAsync() && !r.IsDBNull(0))
                                    {
                                        stateVersion = Convert.ToInt64(r.GetValue(0));
                                        if (dispEventId == primaryEventId)
                                        {
                                            resolvedStateVersion = stateVersion;
                                        }
                                    }
                                    if (isOpEvent && await r.NextResultAsync())
                                    {
                                        while (await r.ReadAsync())
                                        {
                                            if (!r.IsDBNull(0)) otherDispConns.Add(r.GetString(0));
                                        }
                                    }
                                }
                            }

                            if (isOpEvent && otherDispConns.Count > 0)
                            {
                                var checks = await Task.WhenAll(otherDispConns.Select(async cid => (cid, alive: await SignalRManagementHelper.IsConnectionAliveAsync(cid))));
                                var deadIds = checks.Where(x => !x.alive).Select(x => x.cid).ToList();
                                foreach (var deadId in deadIds)
                                {
                                    using var delCmd = new Microsoft.Data.SqlClient.SqlCommand("UPDATE [OP].[tblClientConnection] SET ActiveFlg = 0 WHERE EventID = @EventID AND ConnectionId = @ConnectionId", connDisp);
                                    delCmd.Parameters.AddWithValue("@EventID", dispEventId);
                                    delCmd.Parameters.AddWithValue("@ConnectionId", deadId);
                                    await delCmd.ExecuteNonQueryAsync();
                                }
                            }
                        }

                        if (isOpEvent)
                        {
                            await SignalRManagementHelper.TryPublishConnectionsChangedAsync(_serviceBusClient, dispEventId, stateVersion);
                        }
                    }
                    catch (Exception ex)
                    {
                        _logger.LogWarning(ex, $"Failed to track display connection for EventID={dispEventId} (IsOP={isOpEvent}).");
                    }
                }
            }

            long responseStateVersion = resolvedStateVersion ?? 0;
            bool isPrimaryOpEvent = isOlimpubByEvent.TryGetValue(primaryEventId, out bool primaryOpFlag) && primaryOpFlag;
            if (!resolvedStateVersion.HasValue && isPrimaryOpEvent)
            {
                try
                {
                    using var connState = new SqlConnection(_sqlConnectionString);
                    await connState.OpenAsync();
                    using var stateCmd = new SqlCommand(@"
                        SELECT TOP 1 ISNULL(StateVersion, 0)
                        FROM [OP].[tblEventSettings]
                        WHERE EventID = @EventID;", connState);
                    stateCmd.Parameters.AddWithValue("@EventID", primaryEventId);
                    var scalar = await stateCmd.ExecuteScalarAsync();
                    if (scalar != null && scalar != DBNull.Value)
                    {
                        responseStateVersion = Convert.ToInt64(scalar);
                    }
                }
                catch (Exception ex)
                {
                    _logger.LogWarning(ex, $"Failed to load OP StateVersion for EventID={primaryEventId} during signalr/join.");
                    responseStateVersion = 0;
                }
            }

            string serverUtcNow = DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);

            // Add ONLY the exact groups requested by the client and authorized above (no automatic group duplication)
            var actions = requestedGroups
                .Select(group => new SignalRGroupAction(SignalRGroupActionType.Add)
                {
                    ConnectionId = payload.ConnectionId,
                    GroupName = group
                })
                .ToArray();

            return new SignalRJoinOutput
            {
                Actions = actions,
                HttpResponse = await CreateJsonResponseAsync(req, HttpStatusCode.OK, new
                {
                    ReturnValue = 1,
                    ReturnDescription = "OK",
                    Groups = requestedGroups,
                    StateVersion = responseStateVersion,
                    ServerUtcNow = serverUtcNow
                })
            };
        }
    }
}
