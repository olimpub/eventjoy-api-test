using System;
using System.Data;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text.Encodings.Web;
using System.Text.Json;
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
    public sealed record AfterpartyGuestIdentity(
        long GuestId,
        long EventId,
        string DeviceKey,
        string Nickname,
        string GuestToken,
        DateTimeOffset ExpiresAtUtc);

    /// <summary>
    /// Shared AP guest token extractor/validator (opaque token in [AP].[Guests], inspired by EJ.tblPlayerDevicePass).
    /// Strictly scoped to Afterparty audience endpoints and SignalR event_{id}_participant.
    /// Accepted via:
    /// - Header: X-Ap-Guest-Token: &lt;token&gt;
    /// - Header: Authorization: Bearer &lt;token&gt; (fallback when no valid user JWT)
    /// - Query param: ?guestToken=&lt;token&gt;
    /// </summary>
    public static class AfterpartyGuestAuth
    {
        public const string GuestTokenHeader = "X-Ap-Guest-Token";
        public const string GuestTokenQueryParam = "guestToken";
        public const string GuestTokenPrefix = "apg_";

        public static string GenerateGuestToken()
        {
            return GuestTokenPrefix + Convert.ToHexString(RandomNumberGenerator.GetBytes(32)).ToLowerInvariant();
        }

        public static string? ExtractGuestToken(HttpRequestData req, bool allowBearerFallback = true)
        {
            if (req.Headers.TryGetValues(GuestTokenHeader, out var guestHeaders))
            {
                string? headerVal = guestHeaders.FirstOrDefault()?.Trim();
                if (!string.IsNullOrWhiteSpace(headerVal))
                {
                    return headerVal;
                }
            }

            if (allowBearerFallback && req.Headers.TryGetValues("Authorization", out var authHeaders))
            {
                string? authVal = authHeaders.FirstOrDefault()?.Trim();
                if (!string.IsNullOrWhiteSpace(authVal) &&
                    authVal.StartsWith("Bearer ", StringComparison.OrdinalIgnoreCase))
                {
                    string bearer = authVal.Substring("Bearer ".Length).Trim();
                    if (!string.IsNullOrWhiteSpace(bearer))
                    {
                        return bearer;
                    }
                }
            }

            if (!string.IsNullOrWhiteSpace(req.Url?.Query))
            {
                var query = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
                string? qToken = (query[GuestTokenQueryParam] ?? query["GuestToken"])?.Trim();
                if (!string.IsNullOrWhiteSpace(qToken))
                {
                    return qToken;
                }
            }

            return null;
        }

        public static async Task<AfterpartyGuestIdentity?> TryAuthenticateGuestAsync(
            string connectionString,
            HttpRequestData req,
            CancellationToken ct = default)
        {
            string? token = ExtractGuestToken(req, allowBearerFallback: true);
            if (string.IsNullOrWhiteSpace(token) || token.Length > 128)
            {
                return null;
            }

            using var conn = new SqlConnection(connectionString);
            await conn.OpenAsync(ct);
            return await ValidateGuestTokenAsync(conn, token, ct);
        }

        public static async Task<AfterpartyGuestIdentity?> ValidateGuestTokenAsync(
            SqlConnection conn,
            string token,
            CancellationToken ct = default)
        {
            if (string.IsNullOrWhiteSpace(token) || token.Length > 128)
            {
                return null;
            }

            const string sql = @"
                UPDATE [AP].[Guests]
                SET [LastSeenAt] = SYSDATETIMEOFFSET()
                OUTPUT
                    inserted.[Id],
                    inserted.[EventId],
                    inserted.[DeviceKey],
                    inserted.[Nickname],
                    inserted.[GuestToken],
                    inserted.[ExpiresAtUtc]
                WHERE [GuestToken] = @GuestToken
                  AND [ActiveFlg] = 1
                  AND [ExpiresAtUtc] > SYSDATETIMEOFFSET();";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@GuestToken", token.Trim());

            using var reader = await cmd.ExecuteReaderAsync(ct);
            if (!await reader.ReadAsync(ct))
            {
                return null;
            }

            return new AfterpartyGuestIdentity(
                GuestId: Convert.ToInt64(reader.GetValue(0)),
                EventId: Convert.ToInt64(reader.GetValue(1)),
                DeviceKey: reader.GetString(2),
                Nickname: reader.GetString(3),
                GuestToken: reader.GetString(4),
                ExpiresAtUtc: (DateTimeOffset)reader.GetValue(5));
        }
    }

    public class AfterpartyGuestEndpoints
    {
        private const int DefaultGuestTokenTtlDays = 7;

        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };

        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly int _guestTokenTtlDays;

        public AfterpartyGuestEndpoints(ILoggerFactory loggerFactory, IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<AfterpartyGuestEndpoints>();
            var configuration = serviceProvider.GetService<IConfiguration>();
            _connectionString = configuration?["SqlConnectionString"]
                ?? Environment.GetEnvironmentVariable("SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString app setting is missing.");

            string? ttlRaw = configuration?["ApGuestTokenTtlDays"]
                ?? Environment.GetEnvironmentVariable("ApGuestTokenTtlDays");
            _guestTokenTtlDays = int.TryParse(ttlRaw, out int parsedTtl) && parsedTtl > 0 && parsedTtl <= 30
                ? parsedTtl
                : DefaultGuestTokenTtlDays;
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

        private static bool TryGetPropIgnoreCase(JsonElement obj, string name, out JsonElement val)
        {
            if (obj.ValueKind == JsonValueKind.Object)
            {
                foreach (var prop in obj.EnumerateObject())
                {
                    if (string.Equals(prop.Name, name, StringComparison.OrdinalIgnoreCase))
                    {
                        val = prop.Value;
                        return true;
                    }
                }
            }
            val = default;
            return false;
        }

        // =====================================================================
        // POST /api/ap/guest/join — Anonymous Afterparty guest join (DeviceId + Nickname)
        // =====================================================================
        [Function("JoinAfterpartyGuest")]
        public async Task<HttpResponseData> JoinAfterpartyGuest(
            [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "ap/guest/join")] HttpRequestData req)
        {
            string body = await new StreamReader(req.Body).ReadToEndAsync();
            if (string.IsNullOrWhiteSpace(body))
            {
                return await WriteEnvelopeAsync(
                    req, HttpStatusCode.BadRequest, -1,
                    "EventId, DeviceId és Nickname megadása kötelező.",
                    new { Code = "InvalidRequest" },
                    "InvalidRequest");
            }

            long eventId = 0;
            string? deviceId = null;
            string? nickname = null;

            try
            {
                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind != JsonValueKind.Object)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen JSON objektum.", new { Code = "InvalidRequest" }, "InvalidRequest");
                }

                if (TryGetPropIgnoreCase(doc.RootElement, "EventId", out var evElem))
                {
                    if (evElem.ValueKind == JsonValueKind.Number)
                    {
                        evElem.TryGetInt64(out eventId);
                    }
                    else if (evElem.ValueKind == JsonValueKind.String)
                    {
                        long.TryParse(evElem.GetString()?.Trim(), out eventId);
                    }
                }

                if (TryGetPropIgnoreCase(doc.RootElement, "DeviceId", out var devElem) && devElem.ValueKind == JsonValueKind.String)
                {
                    deviceId = devElem.GetString()?.Trim();
                }

                if (TryGetPropIgnoreCase(doc.RootElement, "Nickname", out var nickElem) && nickElem.ValueKind == JsonValueKind.String)
                {
                    nickname = nickElem.GetString()?.Trim();
                }
            }
            catch (JsonException)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Hibás JSON formátum.", new { Code = "InvalidRequest" }, "InvalidRequest");
            }

            if (eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen vagy hiányzó EventId.", new { Code = "InvalidEventId" }, "InvalidEventId");
            }

            if (string.IsNullOrWhiteSpace(deviceId) || deviceId.Length > 128)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Hiányzó vagy érvénytelen DeviceId (max 128 karakter).", new { Code = "InvalidDeviceId" }, "InvalidDeviceId");
            }

            // Note: Nickname length (2..20) is validated in AP.spJoinGuest ONLY for new devices,
            // because an existing DeviceId on the event always returns its stored Nickname!
            string newGuestToken = AfterpartyGuestAuth.GenerateGuestToken();
            DateTimeOffset expiresAtUtc = DateTimeOffset.UtcNow.AddDays(_guestTokenTtlDays);

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync(req.FunctionContext.CancellationToken);

                using var cmd = new SqlCommand("[AP].[spJoinGuest]", conn);
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.AddWithValue("@EventID", eventId);
                cmd.Parameters.AddWithValue("@DeviceKey", deviceId.ToLowerInvariant());
                cmd.Parameters.AddWithValue("@Nickname", nickname != null ? (object)nickname : DBNull.Value);
                cmd.Parameters.AddWithValue("@NewGuestToken", newGuestToken);
                cmd.Parameters.AddWithValue("@ExpiresAtUtc", expiresAtUtc);

                using var reader = await cmd.ExecuteReaderAsync(req.FunctionContext.CancellationToken);
                if (!await reader.ReadAsync(req.FunctionContext.CancellationToken))
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Váratlan hiba történt a csatlakozáskor.");
                }

                int returnValue = Convert.ToInt32(reader["ReturnValue"]);
                string returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                string? errorCode = reader["ErrorCode"] == DBNull.Value ? null : reader["ErrorCode"]?.ToString();

                if (returnValue != 1)
                {
                    HttpStatusCode statusCode = returnValue switch
                    {
                        -404 => HttpStatusCode.NotFound,
                        -409 => HttpStatusCode.Conflict,
                        -403 => HttpStatusCode.Forbidden,
                        -401 => HttpStatusCode.Unauthorized,
                        _ => HttpStatusCode.BadRequest
                    };

                    return await WriteEnvelopeAsync(
                        req,
                        statusCode,
                        -1,
                        returnDescription,
                        errorCode != null ? new { Code = errorCode } : null,
                        errorCode);
                }

                long guestId = Convert.ToInt64(reader["GuestId"]);
                long resolvedEventId = Convert.ToInt64(reader["EventId"]);
                string resolvedDeviceKey = reader["DeviceKey"]?.ToString() ?? deviceId.ToLowerInvariant();
                string resolvedNickname = reader["Nickname"]?.ToString() ?? string.Empty;
                string resolvedToken = reader["GuestToken"]?.ToString() ?? newGuestToken;
                DateTimeOffset resolvedExpires = (DateTimeOffset)reader["ExpiresAtUtc"];
                bool rejoined = Convert.ToBoolean(reader["Rejoined"]);

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, returnDescription, new
                {
                    GuestId = guestId,
                    EventId = resolvedEventId,
                    DeviceId = resolvedDeviceKey,
                    Nickname = resolvedNickname,
                    Token = resolvedToken,
                    GuestToken = resolvedToken,
                    ExpiresAtUtc = resolvedExpires.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", CultureInfo.InvariantCulture),
                    CallerRole = "audience",
                    IsGuest = true,
                    Rejoined = rejoined
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "JoinAfterpartyGuest SQL error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "JoinAfterpartyGuest error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }
    }
}
