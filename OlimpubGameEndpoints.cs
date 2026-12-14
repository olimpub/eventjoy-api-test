using System;
using System.Collections.Generic;
using System.Data;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading.Tasks;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Extensions.Logging;
using Newtonsoft.Json;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.DependencyInjection;

namespace EventJoy.Api
{
    public class GameChangeDto
    {
        public long EventID { get; set; }
        public string Action { get; set; } = string.Empty;
        public object Payload { get; set; } = new object();
    }

    public class OlimpubGameEndpoints
    {
        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly string _jwtSecret;
        private readonly Azure.Messaging.ServiceBus.ServiceBusClient? _serviceBusClient;

        private static readonly HashSet<string> QuestionStartActions = new(StringComparer.OrdinalIgnoreCase)
        {
            "Op.StartQuestion",
            "Op.StartExtraQuestion",
            "Op.NextQuestion",
            "Op.ReopenQuestion"
        };

        private static readonly HashSet<string> ClockPingActions = new(StringComparer.OrdinalIgnoreCase)
        {
            "Op.StartClock",
            "Op.PauseQuestion",
            "Op.PauseClock"
        };

        public OlimpubGameEndpoints(ILoggerFactory loggerFactory, IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<OlimpubGameEndpoints>();
            _connectionString = Environment.GetEnvironmentVariable("SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString app setting is missing.");
            _jwtSecret = Environment.GetEnvironmentVariable("JwtSecret") ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";
            _serviceBusClient = serviceProvider.GetService<Azure.Messaging.ServiceBus.ServiceBusClient>();
        }

        [Function("OlimpubChangeGame")]
        public async Task<HttpResponseData> ChangeGame([HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "op/game/change")] HttpRequestData req)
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
                string requestBody = await new StreamReader(req.Body).ReadToEndAsync();
                var data = JsonConvert.DeserializeObject<GameChangeDto>(requestBody);

                if (data == null || data.EventID <= 0 || string.IsNullOrEmpty(data.Action))
                {
                    var badReq = req.CreateResponse(System.Net.HttpStatusCode.BadRequest);
                    await badReq.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = "Érvénytelen kérés: EventID és Action kötelező." });
                    return badReq;
                }

                bool isSubmitAnswer = string.Equals(data.Action, "Op.SubmitAnswer", StringComparison.OrdinalIgnoreCase);
                bool isResetEvent = string.Equals(data.Action, "Op.ResetEvent", StringComparison.OrdinalIgnoreCase);
                string jsonForProc = requestBody;
                int? serverElapsedMs = null;
                bool? serverCorrectFlg = null;
                decimal? serverRatio = null;

                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba";
                string? resultJson = null;

                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync();

                    if (isSubmitAnswer)
                    {
                        var submitPrep = await PrepareServerSideSubmitAnswerAsync(conn, data.EventID, requestBody);
                        if (!submitPrep.Ok)
                        {
                            var errRes = req.CreateResponse(System.Net.HttpStatusCode.BadRequest);
                            await errRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = submitPrep.ErrorMessage });
                            return errRes;
                        }

                        jsonForProc = submitPrep.SanitizedJson;
                        serverElapsedMs = submitPrep.ServerElapsedMs;
                        serverCorrectFlg = submitPrep.ServerCorrectFlg;
                        serverRatio = submitPrep.ServerRatio;
                    }

                    var rawOutbox = new List<(string TargetGroup, string EventName, string PayloadJson)>();
                    var disconnectConns = new List<(string ConnectionId, string RoleGroup)>();
                    bool? allowConnChanged = null;

                    using (var cmd = new SqlCommand("[OP].[spChangeGame]", conn))
                    {
                        cmd.CommandType = CommandType.StoredProcedure;
                        cmd.Parameters.AddWithValue("@EventID", data.EventID);
                        cmd.Parameters.AddWithValue("@UserID", userId.Value);
                        cmd.Parameters.AddWithValue("@Action", data.Action);
                        cmd.Parameters.AddWithValue("@Json", jsonForProc);

                        if (isSubmitAnswer)
                        {
                            cmd.Parameters.Add("@ServerElapsedMs", SqlDbType.Int).Value = serverElapsedMs.HasValue ? (object)serverElapsedMs.Value : DBNull.Value;
                            cmd.Parameters.Add("@ServerCorrectFlg", SqlDbType.Bit).Value = serverCorrectFlg.HasValue ? (object)serverCorrectFlg.Value : DBNull.Value;
                            var ratioParam = cmd.Parameters.Add("@ServerRatio", SqlDbType.Decimal);
                            ratioParam.Precision = 5;
                            ratioParam.Scale = 4;
                            ratioParam.Value = serverRatio.HasValue ? (object)serverRatio.Value : DBNull.Value;
                        }

                        using (var reader = await cmd.ExecuteReaderAsync())
                        {
                            // Első ResultSet: HTTP API Válasz
                            if (await reader.ReadAsync())
                            {
                                returnValue = Convert.ToInt32(reader["ReturnValue"]);
                                returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                                for (int i = 0; i < reader.FieldCount; i++)
                                {
                                    if (string.Equals(reader.GetName(i), "ResultJson", StringComparison.OrdinalIgnoreCase))
                                    {
                                        resultJson = reader.IsDBNull(i) ? null : reader.GetString(i);
                                        break;
                                    }
                                }
                            }

                            // Második ResultSet: SignalR Service Bus Outbox!
                            if (returnValue == 1 && await reader.NextResultAsync())
                            {
                                while (await reader.ReadAsync())
                                {
                                    var targetGroup = reader["TargetGroup"]?.ToString();
                                    var eventName = reader["EventName"]?.ToString();
                                    var payloadJson = reader["PayloadJson"]?.ToString();

                                    if (!string.IsNullOrEmpty(targetGroup) && !string.IsNullOrEmpty(eventName) && !string.IsNullOrEmpty(payloadJson))
                                    {
                                        if (eventName == "Op.ConnectionsChanged")
                                        {
                                            if (isResetEvent)
                                            {
                                                allowConnChanged = true;
                                            }
                                            else
                                            {
                                                allowConnChanged ??= SignalRManagementHelper.ShouldEmitConnectionsChanged(data.EventID);
                                                if (!allowConnChanged.Value) continue;
                                            }
                                        }

                                        rawOutbox.Add((targetGroup, eventName, payloadJson));
                                    }
                                }

                                // Harmadik ResultSet (opcionális): lezárandó SignalR kapcsolatok (Op.DisconnectDisplays, Op.ResetEvent)
                                if (await reader.NextResultAsync())
                                {
                                    int roleGroupOrdinal = -1;
                                    for (int i = 0; i < reader.FieldCount; i++)
                                    {
                                        if (string.Equals(reader.GetName(i), "RoleGroup", StringComparison.OrdinalIgnoreCase))
                                        {
                                            roleGroupOrdinal = i;
                                            break;
                                        }
                                    }

                                    while (await reader.ReadAsync())
                                    {
                                        var cid = reader["ConnectionId"]?.ToString();
                                        if (!string.IsNullOrWhiteSpace(cid))
                                        {
                                            string roleGroup = roleGroupOrdinal >= 0 && !reader.IsDBNull(roleGroupOrdinal)
                                                ? reader.GetString(roleGroupOrdinal)
                                                : "display";
                                            disconnectConns.Add((cid, string.IsNullOrWhiteSpace(roleGroup) ? "display" : roleGroup));
                                        }
                                    }
                                }
                            }
                            reader.Close();
                        }
                    }

                    // Determinisztikus szerverkeverés a nem-QM/nem-szervező SignalR kérdéslap pingekre is
                    var messages = new List<Azure.Messaging.ServiceBus.ServiceBusMessage>(rawOutbox.Count);
                    if (returnValue == 1 && rawOutbox.Count > 0)
                    {
                        var eqToQuestionIdCache = new Dictionary<int, int>();

                        foreach (var (targetGroup, eventName, payloadJson) in rawOutbox)
                        {
                            string finalPayloadJson = payloadJson;

                            if (QuestionStartActions.Contains(eventName) && IsNonPrivilegedTargetGroup(targetGroup))
                            {
                                finalPayloadJson = await ShuffleQuestionCardPayloadAsync(
                                    conn, data.EventID, payloadJson, eqToQuestionIdCache);
                            }

                            if (OlimpubDisplayPayloadNormalizer.IsDisplayAction(eventName))
                            {
                                finalPayloadJson = OlimpubDisplayPayloadNormalizer.CanonicalizePingPayload(eventName, finalPayloadJson);
                            }

                            if (ClockPingActions.Contains(eventName))
                            {
                                finalPayloadJson = CanonicalizeClockPingPayload(eventName, finalPayloadJson);
                            }

                            var sbPayload = new
                            {
                                TargetGroup = targetGroup,
                                EventName = eventName,
                                PayloadJson = System.Text.Json.JsonSerializer.Deserialize<object>(finalPayloadJson)
                            };
                            var sbMessage = new Azure.Messaging.ServiceBus.ServiceBusMessage(System.Text.Json.JsonSerializer.Serialize(sbPayload))
                            {
                                MessageId = Guid.NewGuid().ToString()
                            };
                            sbMessage.ApplicationProperties["channel"] = "signalr";
                            messages.Add(sbMessage);
                        }
                    }

                    conn.Close();

                    if (returnValue == 1 && messages.Count > 0)
                    {
                        if (_serviceBusClient != null)
                        {
                            await using var sender = _serviceBusClient.CreateSender(Environment.GetEnvironmentVariable("CommunicationTopic") ?? "communication");
                            await sender.SendMessagesAsync(messages);
                            _logger.LogInformation($"Successfully published {messages.Count} Olimpub SignalR messages to ServiceBus.");
                        }
                        else
                        {
                            _logger.LogWarning("ServiceBusClient is not configured. Real-time updates will not be sent.");
                        }
                    }

                    if (returnValue == 1 && disconnectConns.Count > 0)
                    {
                        await Task.Delay(200);
                        string closeReason = isResetEvent ? "EventReset" : "DisplayDisconnected";
                        await Task.WhenAll(disconnectConns.Select(
                            c => SignalRManagementHelper.RemoveAndCloseConnectionAsync(data.EventID, c.ConnectionId, c.RoleGroup, closeReason)));
                    }

                    if (returnValue == 1 && (
                        string.Equals(data.Action, "Op.DisconnectDisplays", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(data.Action, "Op.ClearTeamMembers", StringComparison.OrdinalIgnoreCase) ||
                        isResetEvent))
                    {
                        OlimpubDataEndpoints.InvalidateConnectionsCache(data.EventID);
                    }
                }

                if (returnValue != 1)
                {
                    var errorRes = req.CreateResponse(System.Net.HttpStatusCode.BadRequest);
                    await errorRes.WriteAsJsonAsync(new { ReturnValue = returnValue, ReturnDescription = returnDescription });
                    return errorRes;
                }

                var response = req.CreateResponse(System.Net.HttpStatusCode.OK);
                if (isSubmitAnswer)
                {
                    // Csak a beküldő HTTP válasza (nincs SignalR): interlude GET helyett memóriába cache-elhető.
                    var body = new Dictionary<string, object?> { ["ReturnValue"] = 1 };
                    if (serverRatio.HasValue)
                    {
                        body["MyAnswerRatio"] = serverRatio.Value;
                        body["MyAnswerCorrect"] = serverRatio.Value >= 1.0000m;
                    }
                    else if (serverCorrectFlg.HasValue)
                    {
                        body["MyAnswerCorrect"] = serverCorrectFlg.Value;
                    }
                    await response.WriteAsJsonAsync(body);
                }
                else if (!string.IsNullOrWhiteSpace(resultJson))
                {
                    var parsedObj = JsonNode.Parse(resultJson) as JsonObject;
                    if (parsedObj != null)
                    {
                        var outObj = new JsonObject
                        {
                            ["ReturnValue"] = 1,
                            ["ReturnDescription"] = returnDescription
                        };
                        foreach (var kv in parsedObj)
                        {
                            outObj[kv.Key] = kv.Value?.DeepClone();
                        }
                        outObj["Result2"] = parsedObj.DeepClone();

                        response.Headers.Add("Content-Type", "application/json; charset=utf-8");
                        await response.WriteStringAsync(outObj.ToJsonString());
                    }
                    else
                    {
                        await response.WriteAsJsonAsync(new
                        {
                            ReturnValue = 1,
                            ReturnDescription = returnDescription
                        });
                    }
                }
                else
                {
                    await response.WriteAsJsonAsync(new
                    {
                        ReturnValue = 1,
                        ReturnDescription = returnDescription
                    });
                }

                return response;
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "Olimpub ChangeGame SQL error");
                var errRes = req.CreateResponse(System.Net.HttpStatusCode.BadRequest);
                await errRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = ex.Message });
                return errRes;
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "Olimpub ChangeGame error");
                var errRes = req.CreateResponse(System.Net.HttpStatusCode.InternalServerError);
                await errRes.WriteAsJsonAsync(new { ReturnValue = -1, ReturnDescription = "Belső szerverhiba történt." });
                return errRes;
            }
        }

        private sealed record SubmitAnswerPrepResult(
            bool Ok,
            string ErrorMessage,
            string SanitizedJson,
            int? ServerElapsedMs,
            bool? ServerCorrectFlg,
            decimal? ServerRatio);

        private static async Task<SubmitAnswerPrepResult> PrepareServerSideSubmitAnswerAsync(
            SqlConnection conn,
            long eventId,
            string rawRequestBody)
        {
            using var doc = JsonDocument.Parse(rawRequestBody);
            JsonElement payloadElement = default;
            if (doc.RootElement.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in doc.RootElement.EnumerateObject())
                {
                    if (string.Equals(prop.Name, "Payload", StringComparison.OrdinalIgnoreCase))
                    {
                        payloadElement = prop.Value;
                        break;
                    }
                }
            }

            int? eventQuestionId = OlimpubAnswerEvaluator.ResolveEventQuestionId(payloadElement);
            if (!eventQuestionId.HasValue || eventQuestionId.Value <= 0)
            {
                return new SubmitAnswerPrepResult(false, "A kérdés már le van zárva vagy nem is aktív!", rawRequestBody, null, null, null);
            }

            var submittedItems = OlimpubAnswerEvaluator.ParseItems(payloadElement);

            // Strip client-supplied Correct, Ratio, ElapsedMs before forwarding JSON to SQL
            string sanitizedJson = System.Text.Json.JsonSerializer.Serialize(new
            {
                EventID = eventId,
                Action = "Op.SubmitAnswer",
                Payload = new
                {
                    EventQuestionID = eventQuestionId.Value,
                    Items = submittedItems
                }
            });

            string? statusCode = null;
            bool activeFlg = false;
            bool clockPaused = false;
            int timeSec = 0;
            DateTime? answerStartedAtUtc = null;
            string? typeCode = null;
            var options = new List<QuestionOptionRecord>();
            var correctAnswers = new List<QuestionCorrectAnswerRecord>();

            const string sql = @"
                SELECT eq.id, eq.QuestionID, eq.StatusCode, eq.ActiveFlg, ISNULL(eq.ClockPaused, 0) AS ClockPaused,
                       ISNULL(eq.TimeSec, 0) AS TimeSec, eq.AnswerStartedAtUtc, qt.Code AS TypeCode
                FROM [OP].[tblEventQuestion] eq
                JOIN [OP].[tblQuestion] q ON eq.QuestionID = q.id
                JOIN [OP].[tblQuestionType] qt ON q.QuestionTypeID = qt.id
                WHERE eq.id = @EventQuestionID AND eq.EventID = @EventID;

                SELECT qo.id, qo.ListType, qo.Value, qo.SortIndex
                FROM [OP].[tblQuestionOption] qo
                JOIN [OP].[tblEventQuestion] eq ON eq.QuestionID = qo.QuestionID
                WHERE eq.id = @EventQuestionID AND eq.EventID = @EventID
                ORDER BY qo.SortIndex ASC, qo.id ASC;

                SELECT ca.OptionID, ca.MatchOptionID, ca.SortIndex, ca.TextValue
                FROM [OP].[tblQuestionCorrectAnswer] ca
                JOIN [OP].[tblEventQuestion] eq ON eq.QuestionID = ca.QuestionID
                WHERE eq.id = @EventQuestionID AND eq.EventID = @EventID;";

            using (var cmd = new SqlCommand(sql, conn))
            {
                cmd.Parameters.AddWithValue("@EventQuestionID", eventQuestionId.Value);
                cmd.Parameters.AddWithValue("@EventID", eventId);

                using (var reader = await cmd.ExecuteReaderAsync())
                {
                    if (!await reader.ReadAsync())
                    {
                        return new SubmitAnswerPrepResult(false, "A kérdés már le van zárva vagy nem is aktív!", sanitizedJson, null, null, null);
                    }

                    statusCode = reader["StatusCode"]?.ToString();
                    activeFlg = reader["ActiveFlg"] != DBNull.Value && Convert.ToBoolean(reader["ActiveFlg"]);
                    clockPaused = reader["ClockPaused"] != DBNull.Value && Convert.ToBoolean(reader["ClockPaused"]);
                    timeSec = reader["TimeSec"] != DBNull.Value ? Convert.ToInt32(reader["TimeSec"]) : 0;
                    typeCode = reader["TypeCode"]?.ToString();

                    object rawStarted = reader["AnswerStartedAtUtc"];
                    if (rawStarted is DateTimeOffset dto)
                    {
                        answerStartedAtUtc = dto.UtcDateTime;
                    }
                    else if (rawStarted is DateTime dt)
                    {
                        answerStartedAtUtc = DateTime.SpecifyKind(dt, DateTimeKind.Utc);
                    }

                    if (await reader.NextResultAsync())
                    {
                        while (await reader.ReadAsync())
                        {
                            options.Add(new QuestionOptionRecord(
                                Id: Convert.ToInt32(reader["id"]),
                                ListType: reader["ListType"]?.ToString() ?? string.Empty,
                                Value: reader["Value"]?.ToString() ?? string.Empty,
                                SortIndex: reader["SortIndex"] != DBNull.Value ? Convert.ToInt32(reader["SortIndex"]) : 0
                            ));
                        }
                    }

                    if (await reader.NextResultAsync())
                    {
                        while (await reader.ReadAsync())
                        {
                            correctAnswers.Add(new QuestionCorrectAnswerRecord(
                                OptionID: reader["OptionID"] == DBNull.Value ? null : Convert.ToInt32(reader["OptionID"]),
                                MatchOptionID: reader["MatchOptionID"] == DBNull.Value ? null : Convert.ToInt32(reader["MatchOptionID"]),
                                SortIndex: reader["SortIndex"] == DBNull.Value ? null : Convert.ToInt32(reader["SortIndex"]),
                                TextValue: reader["TextValue"] == DBNull.Value ? null : reader["TextValue"].ToString()
                            ));
                        }
                    }
                }
            }

            if (!activeFlg || !string.Equals(statusCode, "active", StringComparison.OrdinalIgnoreCase))
            {
                return new SubmitAnswerPrepResult(false, "A kérdés már le van zárva vagy nem is aktív!", sanitizedJson, null, null, null);
            }

            if (string.Equals(typeCode, "no_options", StringComparison.OrdinalIgnoreCase))
            {
                return new SubmitAnswerPrepResult(true, string.Empty, sanitizedJson, 0, false, 0.0000m);
            }

            if (clockPaused || !answerStartedAtUtc.HasValue)
            {
                return new SubmitAnswerPrepResult(false, "A kérdés szünetel vagy még felolvasás alatt van!", sanitizedJson, null, null, null);
            }

            var timeEval = OlimpubAnswerEvaluator.EvaluateElapsedMs(DateTime.UtcNow, answerStartedAtUtc.Value, timeSec);
            if (timeEval.IsExpired)
            {
                return new SubmitAnswerPrepResult(false, "A kérdés már le van zárva vagy nem is aktív!", sanitizedJson, null, null, null);
            }

            var scoreEval = OlimpubAnswerEvaluator.Evaluate(typeCode, submittedItems, correctAnswers, options);

            return new SubmitAnswerPrepResult(
                Ok: true,
                ErrorMessage: string.Empty,
                SanitizedJson: sanitizedJson,
                ServerElapsedMs: timeEval.ElapsedMs,
                ServerCorrectFlg: scoreEval.CorrectFlg,
                ServerRatio: scoreEval.Ratio);
        }

        private static bool IsNonPrivilegedTargetGroup(string targetGroup)
        {
            return targetGroup.EndsWith("_gamer", StringComparison.OrdinalIgnoreCase)
                || targetGroup.EndsWith("_display", StringComparison.OrdinalIgnoreCase);
        }

        private static async Task<string> ShuffleQuestionCardPayloadAsync(
            SqlConnection conn,
            long eventId,
            string payloadJson,
            Dictionary<int, int> eqToQuestionIdCache)
        {
            try
            {
                var root = JsonNode.Parse(payloadJson) as JsonObject;
                if (root == null) return payloadJson;

                string? typeCode = root["TypeCode"]?.GetValue<string>();
                if (!OlimpubOptionShuffler.RequiresServerShuffle(typeCode)) return payloadJson;

                int? eqId = root["EventQuestionID"]?.GetValue<int?>();
                if (!eqId.HasValue || eqId.Value <= 0) return payloadJson;

                if (!eqToQuestionIdCache.TryGetValue(eqId.Value, out int questionId))
                {
                    using var qCmd = new SqlCommand(
                        "SELECT QuestionID FROM [OP].[tblEventQuestion] WHERE id = @EQID AND EventID = @EventID;",
                        conn);
                    qCmd.Parameters.AddWithValue("@EQID", eqId.Value);
                    qCmd.Parameters.AddWithValue("@EventID", eventId);
                    object? scalar = await qCmd.ExecuteScalarAsync();
                    if (scalar == null || scalar == DBNull.Value) return payloadJson;
                    questionId = Convert.ToInt32(scalar);
                    eqToQuestionIdCache[eqId.Value] = questionId;
                }

                var optionsNode = root["Options"];
                if (optionsNode == null) return payloadJson;

                using var optDoc = JsonDocument.Parse(optionsNode.ToJsonString());
                var parsedOptions = OlimpubOptionShuffler.ParseOptions(optDoc.RootElement);
                var prepared = OlimpubOptionShuffler.PrepareNonPrivilegedOptions(parsedOptions, typeCode, eventId, questionId);

                void ApplyShuffled(JsonObject target)
                {
                    target["Options"] = System.Text.Json.JsonSerializer.SerializeToNode(prepared.Options);
                    target["Answers"] = System.Text.Json.JsonSerializer.SerializeToNode(prepared.Answers);
                    target["Matches"] = System.Text.Json.JsonSerializer.SerializeToNode(prepared.Matches);
                    target["Categories"] = System.Text.Json.JsonSerializer.SerializeToNode(prepared.Categories);
                }

                ApplyShuffled(root);
                if (root["Payload"] is JsonObject inner)
                {
                    ApplyShuffled(inner);
                }

                return root.ToJsonString();
            }
            catch
            {
                return payloadJson;
            }
        }

        private static string CanonicalizeClockPingPayload(string eventName, string payloadJson)
        {
            if (string.IsNullOrWhiteSpace(payloadJson)) return payloadJson;

            try
            {
                var root = JsonNode.Parse(payloadJson) as JsonObject;
                if (root == null) return payloadJson;

                var inner = root["Payload"] as JsonObject;

                int? timeSec = TryReadInt(root, "TimeSec") ?? TryReadInt(inner, "TimeSec");
                int? maxMs = timeSec.HasValue ? Math.Max(0, timeSec.Value * 1000) : null;

                int? remainingMs =
                    TryReadInt(root, "RemainingMs") ??
                    TryReadInt(inner, "RemainingMs") ??
                    TryReadInt(root, "ClockLeftMs") ??
                    TryReadInt(inner, "ClockLeftMs") ??
                    TryReadInt(root, "LeftMs") ??
                    TryReadInt(inner, "LeftMs");

                if (!remainingMs.HasValue && string.Equals(eventName, "Op.StartClock", StringComparison.OrdinalIgnoreCase))
                {
                    remainingMs = maxMs ?? 0;
                }

                if (remainingMs.HasValue)
                {
                    int clamped = remainingMs.Value < 0 ? 0 : remainingMs.Value;
                    if (maxMs.HasValue && clamped > maxMs.Value)
                    {
                        clamped = maxMs.Value;
                    }

                    void ApplyClockFields(JsonObject target)
                    {
                        target["RemainingMs"] = clamped;
                        target["ClockLeftMs"] = clamped;
                        target.Remove("LeftMs");
                        target.Remove("leftMs");
                        target.Remove("clockLeftMs");

                        if (target.TryGetPropertyValue("Hold", out var holdVal) && holdVal != null && !target.ContainsKey("ClockHold"))
                        {
                            target["ClockHold"] = holdVal.DeepClone();
                        }
                        else if (target.TryGetPropertyValue("ClockHold", out var clockHoldVal) && clockHoldVal != null && !target.ContainsKey("Hold"))
                        {
                            target["Hold"] = clockHoldVal.DeepClone();
                        }
                    }

                    ApplyClockFields(root);
                    if (inner != null)
                    {
                        ApplyClockFields(inner);
                    }
                }

                return root.ToJsonString();
            }
            catch
            {
                return payloadJson;
            }
        }

        private static int? TryReadInt(JsonObject? obj, string key)
        {
            if (obj == null || !obj.TryGetPropertyValue(key, out var node) || node == null)
            {
                return null;
            }

            if (node is JsonValue val)
            {
                if (val.TryGetValue<int>(out int intVal)) return intVal;
                if (val.TryGetValue<long>(out long longVal)) return (int)Math.Clamp(longVal, int.MinValue, int.MaxValue);
                if (val.TryGetValue<double>(out double dblVal)) return (int)Math.Round(dblVal);
                if (val.TryGetValue<string>(out string? strVal) && int.TryParse(strVal, out int parsed)) return parsed;
            }

            return null;
        }
    }
}
