using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Claims;
using System.Text;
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
    public class AfterpartySpotifyEndpoints
    {
        private const string SpotifyTokenEndpoint = "https://accounts.spotify.com/api/token";
        private const int MaxRedirectUriLength = 512;
        private const int MaxCodeLength = 2048;
        private const int MaxCodeVerifierLength = 2048;

        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };

        private static readonly HttpClient SharedHttpClient = new()
        {
            Timeout = TimeSpan.FromSeconds(10)
        };

        private static readonly string[] SpotifyScopes =
        {
            "streaming",
            "user-read-email",
            "user-read-private",
            "user-read-playback-state",
            "user-modify-playback-state"
        };

        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly string _jwtSecret;
        private readonly string? _spotifyClientId;
        private readonly string? _spotifyClientSecret;
        private readonly string? _spotifyRedirectUri;

        public AfterpartySpotifyEndpoints(ILoggerFactory loggerFactory, IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<AfterpartySpotifyEndpoints>();
            var configuration = serviceProvider.GetService<IConfiguration>();
            _connectionString = configuration?["SqlConnectionString"]
                ?? Environment.GetEnvironmentVariable("SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString app setting is missing.");
            _jwtSecret = configuration?["JwtSecret"]
                ?? Environment.GetEnvironmentVariable("JwtSecret")
                ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";

            _spotifyClientId = ReadConfigValue(configuration, "ApSpotifyClientId");
            _spotifyClientSecret = ReadConfigValue(configuration, "ApSpotifyClientSecret");
            _spotifyRedirectUri = ReadConfigValue(configuration, "ApSpotifyRedirectUri");
        }

        private sealed record CallerIdentity(
            int? UserId,
            string? DeviceKey,
            long? TokenEventId,
            bool IsDisplay,
            bool IsSysadmin = false);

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
            object? result2 = null)
        {
            var envelope = new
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
            return new CallerIdentity(userId, deviceKey, tokenEventId, false, isSysadmin);
        }

        private static async Task<bool> IsUserDjAsync(SqlConnection conn, int userId, long eventId, CancellationToken ct)
        {
            const string sql = @"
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
                  );";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@UserID", userId);
            cmd.Parameters.AddWithValue("@EventID", eventId);

            var result = await cmd.ExecuteScalarAsync(ct);
            return result != null && result != DBNull.Value;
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

        private static (string? Error, string? ErrorDescription) ExtractSpotifyError(string? responseBody)
        {
            if (string.IsNullOrWhiteSpace(responseBody))
            {
                return (null, null);
            }

            try
            {
                using var doc = JsonDocument.Parse(responseBody);
                if (doc.RootElement.ValueKind != JsonValueKind.Object)
                {
                    return (null, null);
                }

                string? error = TryReadStringProperty(doc.RootElement, "error");
                string? description = TryReadStringProperty(doc.RootElement, "error_description");

                if (error != null && error.Length > 100)
                {
                    error = error.Substring(0, 100);
                }

                if (description != null && description.Length > 200)
                {
                    description = description.Substring(0, 200);
                }

                return (error, description);
            }
            catch (JsonException)
            {
                return (null, null);
            }
        }

        // =====================================================================
        // 1. GET /api/ap/spotify/config — DJ Spotify Web Playback config
        // =====================================================================
        [Function("GetAfterpartySpotifyConfig")]
        public async Task<HttpResponseData> GetAfterpartySpotifyConfig(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/spotify/config")] HttpRequestData req)
        {
            var identity = ExtractJwtIdentity(req, _jwtSecret);
            if (identity.UserId == null)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt bejelentkezési token!");
            }

            var queryDict = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            string? eventIdRaw = queryDict["eventId"] ?? queryDict["eventID"];
            if (string.IsNullOrWhiteSpace(eventIdRaw) || !long.TryParse(eventIdRaw.Trim(), out long eventId) || eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen eventId paraméter.");
            }

            if (identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            try
            {
                if (!identity.IsSysadmin)
                {
                    using var conn = new SqlConnection(_connectionString);
                    await conn.OpenAsync(req.FunctionContext.CancellationToken);

                    bool isDj = await IsUserDjAsync(conn, identity.UserId.Value, eventId, req.FunctionContext.CancellationToken);
                    if (!isDj)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nincs DJ vagy szervezői jogosultságod a Spotify lejátszás kezeléséhez.");
                    }
                }

                if (string.IsNullOrWhiteSpace(_spotifyClientId))
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.ServiceUnavailable, -1, "Spotify nincs konfigurálva.");
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    ClientId = _spotifyClientId,
                    RedirectUri = _spotifyRedirectUri,
                    Scopes = SpotifyScopes
                });
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "GetAfterpartySpotifyConfig SQL error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetAfterpartySpotifyConfig error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2. POST /api/ap/spotify/token — DJ Spotify OAuth PKCE code exchange
        // =====================================================================
        [Function("ExchangeAfterpartySpotifyToken")]
        public async Task<HttpResponseData> ExchangeAfterpartySpotifyToken(
            [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "ap/spotify/token")] HttpRequestData req)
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
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Üres kérés: EventId, Code, RedirectUri és CodeVerifier megadása kötelező.");
            }

            long? bodyEventId;
            string? code;
            string? redirectUri;
            string? codeVerifier;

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
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen eventId paraméter.");
                }

                code = TryReadStringProperty(doc.RootElement, "Code");
                redirectUri = TryReadStringProperty(doc.RootElement, "RedirectUri");
                codeVerifier = TryReadStringProperty(doc.RootElement, "CodeVerifier");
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
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen eventId paraméter.");
            }

            long eventId = resolvedEventId.Value;

            if (string.IsNullOrWhiteSpace(code) || string.IsNullOrWhiteSpace(redirectUri) || string.IsNullOrWhiteSpace(codeVerifier))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A Code, RedirectUri és CodeVerifier mezők megadása kötelező.");
            }

            if (redirectUri.Length > MaxRedirectUriLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A RedirectUri hossza legfeljebb 512 karakter lehet.");
            }

            if (code.Length > MaxCodeLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A Code hossza legfeljebb 2048 karakter lehet.");
            }

            if (codeVerifier.Length > MaxCodeVerifierLength)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A CodeVerifier hossza legfeljebb 2048 karakter lehet.");
            }

            if (identity.TokenEventId.HasValue && identity.TokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            try
            {
                CancellationToken ct = req.FunctionContext.CancellationToken;

                if (!identity.IsSysadmin)
                {
                    using var conn = new SqlConnection(_connectionString);
                    await conn.OpenAsync(ct);

                    bool isDj = await IsUserDjAsync(conn, identity.UserId.Value, eventId, ct);
                    if (!isDj)
                    {
                        return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nincs DJ vagy szervezői jogosultságod a Spotify lejátszás kezeléséhez.");
                    }
                }

                if (string.IsNullOrWhiteSpace(_spotifyClientId) || string.IsNullOrWhiteSpace(_spotifyClientSecret))
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.ServiceUnavailable, -1, "Spotify nincs konfigurálva.");
                }

                using var tokenRequest = new HttpRequestMessage(HttpMethod.Post, SpotifyTokenEndpoint)
                {
                    Content = new FormUrlEncodedContent(new Dictionary<string, string>
                    {
                        ["grant_type"] = "authorization_code",
                        ["code"] = code,
                        ["redirect_uri"] = redirectUri,
                        ["code_verifier"] = codeVerifier
                    })
                };

                string basicCredentials = Convert.ToBase64String(
                    Encoding.UTF8.GetBytes($"{_spotifyClientId}:{_spotifyClientSecret}"));
                tokenRequest.Headers.Authorization = new AuthenticationHeaderValue("Basic", basicCredentials);
                tokenRequest.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));

                HttpResponseMessage spotifyResponse;
                try
                {
                    spotifyResponse = await SharedHttpClient.SendAsync(tokenRequest, HttpCompletionOption.ResponseHeadersRead, ct);
                }
                catch (OperationCanceledException) when (!ct.IsCancellationRequested)
                {
                    _logger.LogWarning("Spotify token exchange timed out for EventId={EventId}", eventId);
                    return await WriteEnvelopeAsync(req, HttpStatusCode.ServiceUnavailable, -1, "Spotify token csere sikertelen (időtúllépés).");
                }
                catch (HttpRequestException ex)
                {
                    _logger.LogWarning(ex, "Spotify token exchange network error for EventId={EventId}", eventId);
                    return await WriteEnvelopeAsync(req, HttpStatusCode.ServiceUnavailable, -1, "Spotify token csere sikertelen (hálózati hiba).");
                }

                using (spotifyResponse)
                {
                    string responseBody = await spotifyResponse.Content.ReadAsStringAsync(ct);

                    if (!spotifyResponse.IsSuccessStatusCode)
                    {
                        var (spotifyError, spotifyErrorDescription) = ExtractSpotifyError(responseBody);
                        _logger.LogWarning(
                            "Spotify token exchange failed for EventId={EventId} with HTTP {StatusCode}. Error={SpotifyError}, Description={SpotifyErrorDescription}",
                            eventId,
                            (int)spotifyResponse.StatusCode,
                            spotifyError ?? "unknown",
                            spotifyErrorDescription ?? string.Empty);

                        string detail = (spotifyError, spotifyErrorDescription) switch
                        {
                            (not null, not null) => $" ({spotifyError}: {spotifyErrorDescription})",
                            (not null, null) => $" ({spotifyError})",
                            (null, not null) => $" ({spotifyErrorDescription})",
                            _ => string.Empty
                        };

                        string errorMessage = $"Spotify token csere sikertelen.{detail}";
                        HttpStatusCode mappedStatus = (int)spotifyResponse.StatusCode >= 500
                            ? HttpStatusCode.ServiceUnavailable
                            : HttpStatusCode.BadRequest;

                        return await WriteEnvelopeAsync(req, mappedStatus, -1, errorMessage);
                    }

                    string? accessToken;
                    int expiresIn = 3600;
                    string? refreshToken;
                    string tokenType;

                    try
                    {
                        using var tokenDoc = JsonDocument.Parse(responseBody);
                        if (tokenDoc.RootElement.ValueKind != JsonValueKind.Object)
                        {
                            return await WriteEnvelopeAsync(req, HttpStatusCode.ServiceUnavailable, -1, "Spotify token csere sikertelen.");
                        }

                        accessToken = TryReadStringProperty(tokenDoc.RootElement, "access_token");
                        refreshToken = TryReadStringProperty(tokenDoc.RootElement, "refresh_token");
                        tokenType = TryReadStringProperty(tokenDoc.RootElement, "token_type") ?? "Bearer";

                        if (TryGetPropertyIgnoreCase(tokenDoc.RootElement, "expires_in", out var expiresElem) &&
                            expiresElem.ValueKind == JsonValueKind.Number &&
                            expiresElem.TryGetInt32(out int parsedExpiresIn) &&
                            parsedExpiresIn > 0)
                        {
                            expiresIn = parsedExpiresIn;
                        }
                    }
                    catch (JsonException)
                    {
                        _logger.LogWarning("Spotify token exchange returned non-JSON success body for EventId={EventId}", eventId);
                        return await WriteEnvelopeAsync(req, HttpStatusCode.ServiceUnavailable, -1, "Spotify token csere sikertelen.");
                    }

                    if (string.IsNullOrWhiteSpace(accessToken))
                    {
                        _logger.LogWarning("Spotify token exchange succeeded without access_token for EventId={EventId}", eventId);
                        return await WriteEnvelopeAsync(req, HttpStatusCode.ServiceUnavailable, -1, "Spotify token csere sikertelen.");
                    }

                    return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                    {
                        AccessToken = accessToken,
                        ExpiresIn = expiresIn,
                        RefreshToken = refreshToken,
                        TokenType = tokenType
                    });
                }
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "ExchangeAfterpartySpotifyToken SQL error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "ExchangeAfterpartySpotifyToken error for EventId={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }
    }
}
