using System;
using System.Collections.Generic;
using System.Data;
using System.IO;
using System.Net;
using System.Security.Claims;
using System.Text.Encodings.Web;
using System.Text.Json;
using System.Threading.Tasks;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Azure.Functions.Worker.Http;
using Microsoft.Data.SqlClient;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;

namespace EventJoy.Api
{
    public class SysadminAfterpartyCatalogEndpoints
    {
        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            Encoder = JavaScriptEncoder.UnsafeRelaxedJsonEscaping
        };

        private readonly ILogger _logger;
        private readonly string _connectionString;
        private readonly string _jwtSecret;

        public SysadminAfterpartyCatalogEndpoints(ILoggerFactory loggerFactory, IServiceProvider serviceProvider)
        {
            _logger = loggerFactory.CreateLogger<SysadminAfterpartyCatalogEndpoints>();
            var configuration = serviceProvider.GetService<IConfiguration>();
            _connectionString = configuration?["SqlConnectionString"]
                ?? Environment.GetEnvironmentVariable("SqlConnectionString")
                ?? throw new InvalidOperationException("SqlConnectionString is missing.");
            _jwtSecret = configuration?["JwtSecret"]
                ?? Environment.GetEnvironmentVariable("JwtSecret")
                ?? "eventjoy_nagyon_titkos_es_biztonsagos_256bit_kulcs_2026_!!";
        }

        private static long? ExtractUserId(ClaimsPrincipal principal)
        {
            var userIdClaim = principal.FindFirst(ClaimTypes.NameIdentifier);
            if (userIdClaim != null && long.TryParse(userIdClaim.Value, out long parsedUserId) && parsedUserId > 0)
            {
                return parsedUserId;
            }
            return null;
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

        private static async Task<HttpResponseData> WriteEnvelopeAsync(
            HttpRequestData req,
            HttpStatusCode statusCode,
            int returnValue,
            string returnDescription,
            object? data = null)
        {
            var envelope = new
            {
                ReturnValue = returnValue,
                ReturnDescription = returnDescription,
                Data = data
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

        // =====================================================================
        // 1. GET /api/sysadmin/ap/catalog — Global master catalog search (Sysadmin)
        // =====================================================================
        [Function("SysadminSearchAfterpartyCatalog")]
        public async Task<HttpResponseData> SearchCatalog(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "sysadmin/ap/catalog")] HttpRequestData req)
        {
            var principal = JwtValidator.ValidateTokenAndGetPrincipal(req, _jwtSecret);
            if (principal == null || !JwtValidator.IsSysadmin(principal))
            {
                return req.CreateResponse(HttpStatusCode.Forbidden);
            }

            var userId = ExtractUserId(principal);
            if (userId == null)
            {
                return req.CreateResponse(HttpStatusCode.Unauthorized);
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

            try
            {
                using var conn = new SqlConnection(_connectionString);
                await conn.OpenAsync();
                using var cmd = new SqlCommand("[AP].[spSearchCatalog]", conn);
                cmd.CommandType = CommandType.StoredProcedure;
                cmd.Parameters.AddWithValue("@UserID", userId.Value);
                cmd.Parameters.AddWithValue("@IsSysadmin", 1);
                cmd.Parameters.AddWithValue("@EventID", eventId.HasValue ? (object)eventId.Value : DBNull.Value);
                cmd.Parameters.AddWithValue("@Query", !string.IsNullOrWhiteSpace(q) ? (object)q.Trim() : DBNull.Value);
                cmd.Parameters.AddWithValue("@EraCode", !string.IsNullOrWhiteSpace(era) ? (object)era.Trim() : DBNull.Value);
                cmd.Parameters.AddWithValue("@GenreCode", !string.IsNullOrWhiteSpace(genre) ? (object)genre.Trim() : DBNull.Value);
                cmd.Parameters.AddWithValue("@IsHungarian", isHungarian.HasValue ? (object)(isHungarian.Value ? 1 : 0) : DBNull.Value);
                cmd.Parameters.AddWithValue("@Skip", skip);
                cmd.Parameters.AddWithValue("@Take", take);
                cmd.Parameters.AddWithValue("@Sort", !string.IsNullOrWhiteSpace(sort) ? (object)sort : DBNull.Value);

                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba.";
                int total = 0;
                var items = new List<Dictionary<string, object?>>();

                using (var reader = await cmd.ExecuteReaderAsync())
                {
                    if (await reader.ReadAsync())
                    {
                        returnValue = Convert.ToInt32(reader["ReturnValue"]);
                        returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                        if (returnValue == 1 && reader["Total"] != DBNull.Value)
                        {
                            total = Convert.ToInt32(reader["Total"]);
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
                    }
                }

                foreach (var item in items)
                {
                    if (item.TryGetValue("MediaBlobUrl", out var rawMedia))
                    {
                        var str = rawMedia?.ToString()?.Trim();
                        item["MediaBlobUrl"] = string.IsNullOrEmpty(str) ? null : str;
                    }
                    else
                    {
                        item["MediaBlobUrl"] = null;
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
                _logger.LogError(ex, "SysadminSearchAfterpartyCatalog SQL error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "SysadminSearchAfterpartyCatalog error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 2. GET /api/sysadmin/ap/catalog/lookups — Eras & Genres (Sysadmin)
        // =====================================================================
        [Function("SysadminGetAfterpartyCatalogLookups")]
        public async Task<HttpResponseData> GetCatalogLookups(
            [HttpTrigger(AuthorizationLevel.Anonymous, "get", Route = "sysadmin/ap/catalog/lookups")] HttpRequestData req)
        {
            var principal = JwtValidator.ValidateTokenAndGetPrincipal(req, _jwtSecret);
            if (principal == null || !JwtValidator.IsSysadmin(principal))
            {
                return req.CreateResponse(HttpStatusCode.Forbidden);
            }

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
                _logger.LogError(ex, "SysadminGetAfterpartyCatalogLookups SQL error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "SysadminGetAfterpartyCatalogLookups error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }

        // =====================================================================
        // 3. POST /api/sysadmin/ap/catalog/import — Global catalog import (Sysadmin)
        // =====================================================================
        [Function("SysadminImportAfterpartyCatalog")]
        public async Task<HttpResponseData> ImportCatalog(
            [HttpTrigger(AuthorizationLevel.Anonymous, "post", Route = "sysadmin/ap/catalog/import")] HttpRequestData req)
        {
            var principal = JwtValidator.ValidateTokenAndGetPrincipal(req, _jwtSecret);
            if (principal == null || !JwtValidator.IsSysadmin(principal))
            {
                return req.CreateResponse(HttpStatusCode.Forbidden);
            }

            var userId = ExtractUserId(principal);
            if (userId == null)
            {
                return req.CreateResponse(HttpStatusCode.Unauthorized);
            }

            string requestBody = await new StreamReader(req.Body).ReadToEndAsync();
            if (string.IsNullOrWhiteSpace(requestBody))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Üres kérés: a Rows tömb megadása kötelező.");
            }

            string mode = "skip";
            string? rowsJson = null;

            try
            {
                using var doc = JsonDocument.Parse(requestBody);
                if (doc.RootElement.ValueKind != JsonValueKind.Object)
                {
                    return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen JSON objektum.");
                }

                foreach (var prop in doc.RootElement.EnumerateObject())
                {
                    if (string.Equals(prop.Name, "Mode", StringComparison.OrdinalIgnoreCase))
                    {
                        if (prop.Value.ValueKind == JsonValueKind.String)
                        {
                            var rawMode = prop.Value.GetString()?.Trim().ToLowerInvariant();
                            if (!string.IsNullOrEmpty(rawMode))
                            {
                                mode = rawMode;
                            }
                        }
                        else if (prop.Value.ValueKind != JsonValueKind.Null)
                        {
                            return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen Mode érték (upsert vagy skip engedélyezett).");
                        }
                    }
                    else if (string.Equals(prop.Name, "Rows", StringComparison.OrdinalIgnoreCase))
                    {
                        if (prop.Value.ValueKind == JsonValueKind.Array)
                        {
                            rowsJson = prop.Value.GetRawText();
                        }
                        else
                        {
                            return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A Rows mezőnek JSON tömbnek kell lennie.");
                        }
                    }
                }
            }
            catch (JsonException)
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Hibás JSON formátum.");
            }

            if (mode is not ("upsert" or "skip"))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "Érvénytelen Mode érték (upsert vagy skip engedélyezett).");
            }

            if (string.IsNullOrWhiteSpace(rowsJson))
            {
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, "A Rows tömb megadása kötelező.");
            }

            try
            {
                int returnValue = -1;
                string returnDescription = "Ismeretlen hiba.";
                string? resultJson = null;

                using (var conn = new SqlConnection(_connectionString))
                {
                    await conn.OpenAsync();
                    using var cmd = new SqlCommand("[AP].[spImportCatalog]", conn);
                    cmd.CommandType = CommandType.StoredProcedure;
                    cmd.CommandTimeout = 120;
                    cmd.Parameters.AddWithValue("@UserID", userId.Value);
                    cmd.Parameters.AddWithValue("@Mode", mode);
                    cmd.Parameters.AddWithValue("@RowsJson", rowsJson);

                    using var reader = await cmd.ExecuteReaderAsync();
                    if (await reader.ReadAsync())
                    {
                        returnValue = Convert.ToInt32(reader["ReturnValue"]);
                        returnDescription = reader["ReturnDescription"]?.ToString() ?? string.Empty;
                        resultJson = reader["ResultJson"] == DBNull.Value ? null : reader["ResultJson"]?.ToString();
                    }
                }

                object? data = null;
                if (!string.IsNullOrWhiteSpace(resultJson))
                {
                    try
                    {
                        data = JsonSerializer.Deserialize<JsonElement>(resultJson);
                    }
                    catch
                    {
                        data = null;
                    }
                }

                if (returnValue != 1)
                {
                    return await WriteEnvelopeAsync(req, MapSqlErrorStatus(returnValue), -1, returnDescription, data);
                }

                return await WriteEnvelopeAsync(req, HttpStatusCode.OK, 1, returnDescription, data);
            }
            catch (SqlException ex)
            {
                _logger.LogError(ex, "SysadminImportAfterpartyCatalog SQL error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.BadRequest, -1, ex.Message);
            }
            catch (Exception ex)
            {
                _logger.LogError(ex, "SysadminImportAfterpartyCatalog error");
                return await WriteEnvelopeAsync(req, HttpStatusCode.InternalServerError, -1, "Belső szerverhiba történt.");
            }
        }
    }
}
