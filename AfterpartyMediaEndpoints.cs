using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Claims;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Threading.Tasks;
using Azure;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Azure.Storage.Sas;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;

namespace EventJoy.Api
{
    public class AfterpartyMediaEndpoints
    {
        public const string ContainerName = "ap-media";
        public const long MaxAudioSizeBytes = 20L * 1024 * 1024; // 20 MB

        private static readonly HashSet<string> AllowedAudioContentTypes = new(StringComparer.OrdinalIgnoreCase)
        {
            "audio/mpeg",
            "audio/mp3",
            "audio/wav",
            "audio/x-wav"
        };

        // Mirrors AP.spChangeAfterparty @IsDJ role codes
        private static readonly string[] DjAllowedRoles =
        {
            "organizer",
            "owner",
            "host",
            "game_master",
            "gamemaster",
            "quizmaster",
            "qm",
            "staff",
            "contributor",
            "dj"
        };

        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };

        private readonly ILogger _logger;
        private readonly string _sqlConnectionString;
        private readonly string _jwtSecret;
        private readonly string _storageConnectionString;

        public AfterpartyMediaEndpoints(ILoggerFactory loggerFactory, IConfiguration configuration)
        {
            _logger = loggerFactory.CreateLogger<AfterpartyMediaEndpoints>();
            _sqlConnectionString = configuration["SqlConnectionString"]
                ?? Environment.GetEnvironmentVariable("SqlConnectionString")
                ?? string.Empty;
            _jwtSecret = configuration["JwtSecret"]
                ?? Environment.GetEnvironmentVariable("JwtSecret")
                ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";
            _storageConnectionString = configuration["AzureWebJobsStorage"]
                ?? Environment.GetEnvironmentVariable("AzureWebJobsStorage")
                ?? string.Empty;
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

        /// <summary>
        /// Resolves the expected EventJoy ap-media container base URL (no trailing slash, no SAS),
        /// e.g. https://&lt;account&gt;.blob.core.windows.net/ap-media
        /// using optional ApMediaBlobHost config first, then AzureWebJobsStorage.
        /// </summary>
        public static string? ResolveAllowedBlobBaseUrl(string? apMediaBlobHost, string? storageConnectionString)
        {
            if (!string.IsNullOrWhiteSpace(apMediaBlobHost))
            {
                var trimmed = apMediaBlobHost.Trim().TrimEnd('/');
                if (!trimmed.StartsWith("http://", StringComparison.OrdinalIgnoreCase) &&
                    !trimmed.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                {
                    trimmed = "https://" + trimmed;
                }

                if (Uri.TryCreate(trimmed, UriKind.Absolute, out var customUri) &&
                    (customUri.Scheme == Uri.UriSchemeHttp || customUri.Scheme == Uri.UriSchemeHttps))
                {
                    var baseStr = customUri.GetLeftPart(UriPartial.Path).TrimEnd('/');
                    if (!baseStr.EndsWith("/" + ContainerName, StringComparison.OrdinalIgnoreCase))
                    {
                        baseStr += "/" + ContainerName;
                    }
                    return baseStr;
                }
            }

            if (!string.IsNullOrWhiteSpace(storageConnectionString))
            {
                try
                {
                    var containerClient = new BlobServiceClient(storageConnectionString).GetBlobContainerClient(ContainerName);
                    return containerClient.Uri.GetLeftPart(UriPartial.Path).TrimEnd('/');
                }
                catch
                {
                    // Fallback handled in SQL procedure (*.blob.core.windows.net/ap-media/{EventID}/)
                }
            }

            return null;
        }

        // =====================================================================
        // GET /api/ap/tracks/upload-url — Azure Blob SAS PUT URL for local audio
        // =====================================================================
        [Function("GetAfterpartyTrackUploadUrl")]
        public async Task<HttpResponseData> GetUploadUrl(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "ap/tracks/upload-url")] HttpRequestData req)
        {
            var principal = JwtValidator.ValidateTokenAndGetPrincipal(req, _jwtSecret);
            int? userId = null;
            long? tokenEventId = null;

            if (principal != null)
            {
                var userIdClaim = principal.FindFirst(ClaimTypes.NameIdentifier);
                if (userIdClaim != null && int.TryParse(userIdClaim.Value, out int parsedUserId))
                {
                    userId = parsedUserId;
                }

                var eventIdClaim = principal.FindFirst("EventId")?.Value;
                if (!string.IsNullOrWhiteSpace(eventIdClaim) && long.TryParse(eventIdClaim, out long parsedEventId) && parsedEventId > 0)
                {
                    tokenEventId = parsedEventId;
                }
            }

            if (userId == null)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Unauthorized, -1, "Érvénytelen vagy lejárt bejelentkezési token!");
            }

            var query = System.Web.HttpUtility.ParseQueryString(req.Url.Query);
            if (!long.TryParse(query["eventId"], out long eventId) || eventId <= 0)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen vagy hiányzó eventId.");
            }

            if (tokenEventId.HasValue && tokenEventId.Value != eventId)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Ez az eszköz-token másik eseményhez tartozik.");
            }

            string? fileName = query["fileName"]?.Trim();
            string? rawContentType = query["contentType"]?.Trim();
            string? normalizedContentType = string.IsNullOrWhiteSpace(rawContentType)
                ? null
                : rawContentType.Split(';')[0].Trim().ToLowerInvariant();

            if (string.IsNullOrEmpty(normalizedContentType) || !AllowedAudioContentTypes.Contains(normalizedContentType))
            {
                return await WriteEnvelopeAsync(
                    req,
                    HttpStatusCode.BadRequest,
                    -1,
                    "Csak MP3 vagy WAV hangfájl engedélyezett (audio/mpeg, audio/mp3, audio/wav, audio/x-wav).");
            }

            long sizeInBytes = 0;
            string? rawSize = query["sizeInBytes"];
            if (!string.IsNullOrWhiteSpace(rawSize))
            {
                if (!long.TryParse(rawSize.Trim(), out sizeInBytes) || sizeInBytes < 0)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen sizeInBytes érték.");
                }
            }

            if (sizeInBytes > MaxAudioSizeBytes)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A hangfájl túl nagy (max 20 MB).");
            }

            try
            {
                bool isDj = await CheckRoleAsync(eventId, userId.Value, DjAllowedRoles);
                if (!isDj)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.Forbidden, -1, "Nincs DJ vagy szervezői jogosultságod hangfájl feltöltéséhez.");
                }
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetAfterpartyTrackUploadUrl role check error for EventID={EventId}, UserID={UserId}", eventId, userId.Value);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }

            if (string.IsNullOrWhiteSpace(_storageConnectionString))
            {
                _logger.LogError("AzureWebJobsStorage is missing for GetAfterpartyTrackUploadUrl.");
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "A tárhely konfiguráció hiányzik.");
            }

            try
            {
                string ext = ResolveAudioExtension(normalizedContentType);
                string mediaKey = Guid.NewGuid().ToString("N").Substring(0, 8) + "-aud" + ext;
                string blobName = $"{eventId}/{mediaKey}";

                BlobServiceClient blobServiceClient = new BlobServiceClient(_storageConnectionString);
                BlobContainerClient containerClient = blobServiceClient.GetBlobContainerClient(ContainerName);

                // Mirror op-media browser playback (SAS-free BlobUrl via container anonymous blob read).
                // Fall back to private container creation if the storage account disallows public access.
                try
                {
                    await containerClient.CreateIfNotExistsAsync(PublicAccessType.Blob);
                }
                catch (RequestFailedException ex) when (
                    string.Equals(ex.ErrorCode, "PublicAccessNotPermitted", StringComparison.OrdinalIgnoreCase) ||
                    ex.Status == (int)HttpStatusCode.Conflict ||
                    ex.Status == (int)HttpStatusCode.Forbidden)
                {
                    await containerClient.CreateIfNotExistsAsync();
                }

                BlobClient blobClient = containerClient.GetBlobClient(blobName);

                BlobSasBuilder sasBuilder = new BlobSasBuilder
                {
                    BlobContainerName = containerClient.Name,
                    BlobName = blobClient.Name,
                    Resource = "b",
                    StartsOn = DateTimeOffset.UtcNow.AddMinutes(-5),
                    ExpiresOn = DateTimeOffset.UtcNow.AddMinutes(15)
                };
                sasBuilder.SetPermissions(BlobSasPermissions.Write);

                Uri sasUri = blobClient.GenerateSasUri(sasBuilder);
                string blobUrl = blobClient.Uri.GetLeftPart(UriPartial.Path);

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, "OK", new
                {
                    MediaKey = mediaKey,
                    SasUrl = sasUri.ToString(),
                    BlobUrl = blobUrl
                });
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "GetAfterpartyTrackUploadUrl blob SAS error for EventID={EventId}", eventId);
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt a feltöltési URL generálásakor.");
            }
        }

        private static string ResolveAudioExtension(string normalizedContentType)
        {
            return normalizedContentType is "audio/wav" or "audio/x-wav"
                ? ".wav"
                : ".mp3";
        }

        private async Task<bool> CheckRoleAsync(long eventId, int userId, string[] allowedRoles)
        {
            using var conn = new SqlConnection(_sqlConnectionString);
            await conn.OpenAsync();

            var roleParamNames = new List<string>(allowedRoles.Length);
            using var cmd = new SqlCommand { Connection = conn };
            cmd.Parameters.AddWithValue("@EventID", eventId);
            cmd.Parameters.AddWithValue("@UserID", userId);

            for (int i = 0; i < allowedRoles.Length; i++)
            {
                string paramName = $"@Role{i}";
                roleParamNames.Add(paramName);
                cmd.Parameters.AddWithValue(paramName, allowedRoles[i].Trim().ToLowerInvariant());
            }

            cmd.CommandText = $@"
                SELECT CAST(ISNULL(MAX(CASE
                    WHEN r.RoleTypeID IN (1, 2)
                      OR r.id = 7
                      OR LOWER(LTRIM(RTRIM(ISNULL(r.Code, N'')))) IN ({string.Join(", ", roleParamNames)})
                    THEN 1 ELSE 0 END), 0) AS BIT)
                FROM [EJ].[tblEvent] e
                INNER JOIN [EJ].[tblEventUser] eu ON eu.EventID = e.id
                LEFT JOIN [EJ].[tblEventRole] er ON eu.EventRoleID = er.id
                LEFT JOIN [EJ].[tblRole] r ON er.RoleID = r.id
                WHERE e.id = @EventID
                  AND e.ActiveFlg = 1
                  AND eu.UserID = @UserID
                  AND eu.ActiveFlg = 1;";

            object? scalarResult = await cmd.ExecuteScalarAsync();
            return scalarResult != null && scalarResult != DBNull.Value && Convert.ToBoolean(scalarResult);
        }
    }
}
