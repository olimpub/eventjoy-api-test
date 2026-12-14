using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging;

namespace EventJoy.Api
{
    public sealed record YouTubeSearchItem(
        string VideoId,
        string Title,
        string ChannelTitle,
        int? DurationSeconds,
        string? Duration,
        string? ThumbnailUrl);

    public sealed record YouTubeVideoMetadata(
        string VideoId,
        string Title,
        string ChannelTitle,
        int? DurationSeconds,
        string? Duration,
        string? ThumbnailUrl);

    public sealed record YouTubeSearchResult(
        bool Success,
        List<YouTubeSearchItem> Items,
        HttpStatusCode? UpstreamStatusCode,
        string? ErrorMessage,
        bool IsQuotaError = false);

    public sealed record YouTubeVideoLookupResult(
        bool Success,
        bool NotFound,
        YouTubeVideoMetadata? Video,
        HttpStatusCode? UpstreamStatusCode,
        string? ErrorMessage);

    /// <summary>
    /// Resolves and searches YouTube videos via YouTube Data API v3 (search.list &amp; videos.list).
    /// Reads optional ApYouTubeApiKey (fallback: YouTubeApiKey). Never logs API keys.
    /// </summary>
    public sealed class AfterpartyYouTubeResolver
    {
        private const string SearchEndpoint = "https://www.googleapis.com/youtube/v3/search";
        private const string VideosEndpoint = "https://www.googleapis.com/youtube/v3/videos";

        private static readonly Regex VideoIdRegex = new(
            @"^[A-Za-z0-9_-]{11}$",
            RegexOptions.Compiled);

        private static readonly Regex Iso8601DurationRegex = new(
            @"^P(?:(?<d>\d+)D)?(?:T(?:(?<h>\d+)H)?(?:(?<m>\d+)M)?(?:(?<s>\d+)S)?)?$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex TrailingYouTubeTagRegex = new(
            @"\s*[\(\[](?:official\s+(?:music\s+)?video|official\s+audio|official\s+lyric(?:s)?\s+video|official\s+visualizer|music\s+video|lyric(?:s)?\s+video|lyrics?|audio|video|visualizer|hd|hq|4k|uhd|remastered(?:\s+\d{4})?)[\)\]]\s*$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex TopicChannelSuffixRegex = new(
            @"\s*-\s*Topic$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly string[] ArtistTitleSeparators =
        {
            " - ",
            " – ",
            " — ",
            " | ",
            " : "
        };

        private static readonly HttpClient SharedHttpClient = new()
        {
            Timeout = TimeSpan.FromSeconds(10)
        };

        private readonly ILogger<AfterpartyYouTubeResolver> _logger;
        private readonly string? _apiKey;

        public AfterpartyYouTubeResolver(ILogger<AfterpartyYouTubeResolver> logger, IConfiguration? configuration = null)
        {
            _logger = logger;
            _apiKey = ResolveApiKey(configuration);
        }

        public bool IsConfigured => !string.IsNullOrWhiteSpace(_apiKey);

        public static bool IsValidVideoId(string? videoId) =>
            !string.IsNullOrWhiteSpace(videoId) && VideoIdRegex.IsMatch(videoId.Trim());

        /// <summary>
        /// Accepts either a raw 11-char YouTube VideoId or a supported YouTube URL and returns the normalized 11-char VideoId.
        /// </summary>
        public static string? NormalizeVideoId(string? input)
        {
            if (string.IsNullOrWhiteSpace(input))
            {
                return null;
            }

            string trimmed = input.Trim();
            if (VideoIdRegex.IsMatch(trimmed))
            {
                return trimmed;
            }

            var parsed = AfterpartyLinkParser.Parse(trimmed);
            if (!string.IsNullOrWhiteSpace(parsed.YouTubeVideoId) && VideoIdRegex.IsMatch(parsed.YouTubeVideoId))
            {
                return parsed.YouTubeVideoId;
            }

            return null;
        }

        public static int? ParseIso8601DurationSeconds(string? isoDuration)
        {
            if (string.IsNullOrWhiteSpace(isoDuration))
            {
                return null;
            }

            var match = Iso8601DurationRegex.Match(isoDuration.Trim());
            if (!match.Success)
            {
                return null;
            }

            long totalSeconds = 0;
            if (match.Groups["d"].Success && long.TryParse(match.Groups["d"].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out long days))
            {
                totalSeconds += days * 86400;
            }
            if (match.Groups["h"].Success && long.TryParse(match.Groups["h"].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out long hours))
            {
                totalSeconds += hours * 3600;
            }
            if (match.Groups["m"].Success && long.TryParse(match.Groups["m"].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out long minutes))
            {
                totalSeconds += minutes * 60;
            }
            if (match.Groups["s"].Success && long.TryParse(match.Groups["s"].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out long seconds))
            {
                totalSeconds += seconds;
            }

            if (totalSeconds <= 0 || totalSeconds > int.MaxValue)
            {
                return null;
            }

            return (int)totalSeconds;
        }

        public static string? FormatDuration(int? totalSeconds)
        {
            if (!totalSeconds.HasValue || totalSeconds.Value <= 0)
            {
                return null;
            }

            int hours = totalSeconds.Value / 3600;
            int minutes = (totalSeconds.Value % 3600) / 60;
            int seconds = totalSeconds.Value % 60;

            return hours > 0
                ? $"{hours}:{minutes:D2}:{seconds:D2}"
                : $"{minutes}:{seconds:D2}";
        }

        /// <summary>
        /// Heuristic parser splitting common YouTube video titles ("Artist - Title (Official Video)") into Artist &amp; Title.
        /// Falls back to cleaned channelTitle as Artist when no separator is present.
        /// </summary>
        public static (string Artist, string Title) ParseArtistAndTitle(string? rawTitle, string? channelTitle = null)
        {
            string decodedTitle = WebUtility.HtmlDecode(rawTitle ?? string.Empty).Trim();
            string decodedChannel = WebUtility.HtmlDecode(channelTitle ?? string.Empty).Trim();

            if (string.IsNullOrWhiteSpace(decodedTitle))
            {
                return (CleanChannelArtist(decodedChannel), string.Empty);
            }

            string cleaned = decodedTitle;
            for (int i = 0; i < 3; i++)
            {
                string next = TrailingYouTubeTagRegex.Replace(cleaned, string.Empty).Trim();
                if (string.IsNullOrWhiteSpace(next) || string.Equals(next, cleaned, StringComparison.Ordinal))
                {
                    break;
                }
                cleaned = next;
            }

            foreach (string sep in ArtistTitleSeparators)
            {
                int idx = cleaned.IndexOf(sep, StringComparison.Ordinal);
                if (idx > 0 && idx + sep.Length < cleaned.Length)
                {
                    string left = cleaned.Substring(0, idx).Trim();
                    string right = cleaned.Substring(idx + sep.Length).Trim();
                    if (!string.IsNullOrWhiteSpace(left) && !string.IsNullOrWhiteSpace(right))
                    {
                        return (left, right);
                    }
                }
            }

            return (CleanChannelArtist(decodedChannel), cleaned);
        }

        private static string CleanChannelArtist(string channelTitle)
        {
            if (string.IsNullOrWhiteSpace(channelTitle))
            {
                return string.Empty;
            }

            return TopicChannelSuffixRegex.Replace(channelTitle.Trim(), string.Empty).Trim();
        }

        private static string? ResolveApiKey(IConfiguration? configuration)
        {
            string? key = configuration?["ApYouTubeApiKey"]
                ?? Environment.GetEnvironmentVariable("ApYouTubeApiKey");

            if (string.IsNullOrWhiteSpace(key))
            {
                key = configuration?["YouTubeApiKey"]
                    ?? Environment.GetEnvironmentVariable("YouTubeApiKey");
            }

            return string.IsNullOrWhiteSpace(key) ? null : key.Trim();
        }

        private static string? ExtractThumbnailUrl(JsonElement snippetElem)
        {
            if (snippetElem.ValueKind != JsonValueKind.Object ||
                !snippetElem.TryGetProperty("thumbnails", out var thumbsElem) ||
                thumbsElem.ValueKind != JsonValueKind.Object)
            {
                return null;
            }

            foreach (string size in new[] { "medium", "high", "default" })
            {
                if (thumbsElem.TryGetProperty(size, out var thumbObj) &&
                    thumbObj.ValueKind == JsonValueKind.Object &&
                    thumbObj.TryGetProperty("url", out var urlElem) &&
                    urlElem.ValueKind == JsonValueKind.String)
                {
                    string? url = urlElem.GetString()?.Trim();
                    if (!string.IsNullOrWhiteSpace(url))
                    {
                        return url;
                    }
                }
            }

            return null;
        }

        private static string ExtractSanitizedApiError(string? rawError)
        {
            if (string.IsNullOrWhiteSpace(rawError))
            {
                return string.Empty;
            }

            try
            {
                using var doc = JsonDocument.Parse(rawError);
                if (doc.RootElement.ValueKind == JsonValueKind.Object &&
                    doc.RootElement.TryGetProperty("error", out var errObj) &&
                    errObj.ValueKind == JsonValueKind.Object)
                {
                    string? msg = errObj.TryGetProperty("message", out var msgElem) && msgElem.ValueKind == JsonValueKind.String
                        ? msgElem.GetString()?.Trim()
                        : null;
                    if (!string.IsNullOrWhiteSpace(msg))
                    {
                        return msg.Length > 200 ? msg.Substring(0, 200) : msg;
                    }
                }
            }
            catch
            {
                // Ignore parse error; fall back to truncated snippet
            }

            string trimmed = rawError.Trim();
            return trimmed.Length > 200 ? trimmed.Substring(0, 200) : trimmed;
        }

        public async Task<string?> ResolveVideoIdAsync(string artist, string title, CancellationToken ct = default)
        {
            if (string.IsNullOrWhiteSpace(_apiKey))
            {
                return null;
            }

            string query = string.Join(
                " ",
                new[] { artist?.Trim(), title?.Trim() }.Where(part => !string.IsNullOrWhiteSpace(part)));

            if (string.IsNullOrWhiteSpace(query))
            {
                return null;
            }

            string requestUrl =
                $"{SearchEndpoint}?part=id&type=video&maxResults=1&fields=items/id/videoId" +
                $"&q={Uri.EscapeDataString(query)}&key={Uri.EscapeDataString(_apiKey)}";

            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, requestUrl);
                using var response = await SharedHttpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);

                if (!response.IsSuccessStatusCode)
                {
                    string errorSnippet = string.Empty;
                    try
                    {
                        string rawError = await response.Content.ReadAsStringAsync(ct);
                        errorSnippet = ExtractSanitizedApiError(rawError);
                    }
                    catch
                    {
                        // Ignore body read error when logging warning
                    }

                    _logger.LogWarning(
                        "YouTube Data API search.list failed with status {StatusCode} for query '{Query}'. Error: {ErrorSnippet}",
                        (int)response.StatusCode,
                        query,
                        errorSnippet);
                    return null;
                }

                await using var stream = await response.Content.ReadAsStreamAsync(ct);
                using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct);

                if (doc.RootElement.ValueKind != JsonValueKind.Object ||
                    !doc.RootElement.TryGetProperty("items", out var itemsElem) ||
                    itemsElem.ValueKind != JsonValueKind.Array)
                {
                    return null;
                }

                foreach (var item in itemsElem.EnumerateArray())
                {
                    if (item.ValueKind == JsonValueKind.Object &&
                        item.TryGetProperty("id", out var idElem) &&
                        idElem.ValueKind == JsonValueKind.Object &&
                        idElem.TryGetProperty("videoId", out var videoIdElem) &&
                        videoIdElem.ValueKind == JsonValueKind.String)
                    {
                        string? videoId = videoIdElem.GetString()?.Trim();
                        if (!string.IsNullOrWhiteSpace(videoId) && videoId.Length <= 32)
                        {
                            return videoId;
                        }
                    }
                }

                return null;
            }
            catch (OperationCanceledException ex)
            {
                _logger.LogWarning(ex, "YouTube Data API search.list timed out or was cancelled for query '{Query}'.", query);
                return null;
            }
            catch (Exception ex)
            {
                _logger.LogWarning(ex, "YouTube Data API search.list failed for query '{Query}'.", query);
                return null;
            }
        }

        public async Task<YouTubeSearchResult> SearchVideosAsync(string query, int maxResults = 10, CancellationToken ct = default)
        {
            if (string.IsNullOrWhiteSpace(_apiKey))
            {
                return new YouTubeSearchResult(false, new List<YouTubeSearchItem>(), null, "YouTube API nincs konfigurálva.");
            }

            string trimmedQuery = (query ?? string.Empty).Trim();
            if (string.IsNullOrWhiteSpace(trimmedQuery))
            {
                return new YouTubeSearchResult(true, new List<YouTubeSearchItem>(), HttpStatusCode.OK, null);
            }

            int clampedMax = Math.Clamp(maxResults, 1, 20);
            string searchUrl =
                $"{SearchEndpoint}?part=snippet&type=video&maxResults={clampedMax}" +
                $"&q={Uri.EscapeDataString(trimmedQuery)}&key={Uri.EscapeDataString(_apiKey)}";

            var rawItems = new List<(string VideoId, string Title, string ChannelTitle, string? ThumbnailUrl)>();

            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, searchUrl);
                using var response = await SharedHttpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);

                if (!response.IsSuccessStatusCode)
                {
                    string rawError = string.Empty;
                    string errorSnippet = string.Empty;
                    try
                    {
                        rawError = await response.Content.ReadAsStringAsync(ct);
                        errorSnippet = ExtractSanitizedApiError(rawError);
                    }
                    catch
                    {
                        // Ignore body read error
                    }

                    bool isQuotaError =
                        response.StatusCode == HttpStatusCode.TooManyRequests ||
                        (response.StatusCode == HttpStatusCode.Forbidden && (
                            rawError.Contains("quotaExceeded", StringComparison.OrdinalIgnoreCase) ||
                            rawError.Contains("dailyLimitExceeded", StringComparison.OrdinalIgnoreCase) ||
                            rawError.Contains("rateLimitExceeded", StringComparison.OrdinalIgnoreCase) ||
                            rawError.Contains("userRateLimitExceeded", StringComparison.OrdinalIgnoreCase) ||
                            errorSnippet.Contains("quota", StringComparison.OrdinalIgnoreCase)));

                    _logger.LogWarning(
                        "YouTube Data API search.list (list) failed with status {StatusCode} (Quota={IsQuota}) for query '{Query}'. Error: {ErrorSnippet}",
                        (int)response.StatusCode,
                        isQuotaError,
                        trimmedQuery,
                        errorSnippet);

                    return new YouTubeSearchResult(
                        false,
                        new List<YouTubeSearchItem>(),
                        response.StatusCode,
                        isQuotaError
                            ? "A YouTube keresési kvóta jelenleg kimerült. Próbáld újra később!"
                            : "YouTube keresés sikertelen.",
                        IsQuotaError: isQuotaError);
                }

                await using var stream = await response.Content.ReadAsStreamAsync(ct);
                using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct);

                if (doc.RootElement.ValueKind == JsonValueKind.Object &&
                    doc.RootElement.TryGetProperty("items", out var itemsElem) &&
                    itemsElem.ValueKind == JsonValueKind.Array)
                {
                    var seenIds = new HashSet<string>(StringComparer.Ordinal);
                    foreach (var item in itemsElem.EnumerateArray())
                    {
                        if (item.ValueKind != JsonValueKind.Object) continue;

                        if (!item.TryGetProperty("id", out var idElem) ||
                            idElem.ValueKind != JsonValueKind.Object ||
                            !idElem.TryGetProperty("videoId", out var videoIdElem) ||
                            videoIdElem.ValueKind != JsonValueKind.String)
                        {
                            continue;
                        }

                        string? videoId = videoIdElem.GetString()?.Trim();
                        if (string.IsNullOrWhiteSpace(videoId) || videoId.Length > 32 || !seenIds.Add(videoId))
                        {
                            continue;
                        }

                        string title = string.Empty;
                        string channelTitle = string.Empty;
                        string? thumbnailUrl = null;

                        if (item.TryGetProperty("snippet", out var snippetElem) &&
                            snippetElem.ValueKind == JsonValueKind.Object)
                        {
                            if (snippetElem.TryGetProperty("title", out var titleElem) && titleElem.ValueKind == JsonValueKind.String)
                            {
                                title = WebUtility.HtmlDecode(titleElem.GetString() ?? string.Empty).Trim();
                            }

                            if (snippetElem.TryGetProperty("channelTitle", out var channelElem) && channelElem.ValueKind == JsonValueKind.String)
                            {
                                channelTitle = WebUtility.HtmlDecode(channelElem.GetString() ?? string.Empty).Trim();
                            }

                            thumbnailUrl = ExtractThumbnailUrl(snippetElem);
                        }

                        rawItems.Add((videoId, title, channelTitle, thumbnailUrl));
                    }
                }
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                _logger.LogWarning("YouTube Data API search.list timed out for query '{Query}'.", trimmedQuery);
                return new YouTubeSearchResult(false, new List<YouTubeSearchItem>(), null, "YouTube keresés időtúllépés miatt sikertelen.");
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                _logger.LogWarning(ex, "YouTube Data API search.list error for query '{Query}'.", trimmedQuery);
                return new YouTubeSearchResult(false, new List<YouTubeSearchItem>(), null, "YouTube keresés sikertelen.");
            }

            if (rawItems.Count == 0)
            {
                return new YouTubeSearchResult(true, new List<YouTubeSearchItem>(), HttpStatusCode.OK, null);
            }

            var durationsByVideoId = await FetchDurationsAsync(rawItems.Select(x => x.VideoId).ToList(), ct);

            var results = new List<YouTubeSearchItem>(rawItems.Count);
            foreach (var raw in rawItems)
            {
                int? durationSeconds = durationsByVideoId.TryGetValue(raw.VideoId, out int parsedSec)
                    ? parsedSec
                    : (int?)null;

                results.Add(new YouTubeSearchItem(
                    raw.VideoId,
                    raw.Title,
                    raw.ChannelTitle,
                    durationSeconds,
                    FormatDuration(durationSeconds),
                    raw.ThumbnailUrl));
            }

            return new YouTubeSearchResult(true, results, HttpStatusCode.OK, null);
        }

        private async Task<Dictionary<string, int>> FetchDurationsAsync(List<string> videoIds, CancellationToken ct)
        {
            var durations = new Dictionary<string, int>(StringComparer.Ordinal);
            if (string.IsNullOrWhiteSpace(_apiKey) || videoIds.Count == 0)
            {
                return durations;
            }

            string idsCsv = string.Join(",", videoIds);
            string videosUrl =
                $"{VideosEndpoint}?part=contentDetails&id={Uri.EscapeDataString(idsCsv)}" +
                $"&fields=items(id,contentDetails/duration)&key={Uri.EscapeDataString(_apiKey)}";

            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, videosUrl);
                using var response = await SharedHttpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);

                if (!response.IsSuccessStatusCode)
                {
                    _logger.LogWarning(
                        "YouTube Data API videos.list (durations) failed with status {StatusCode} for {Count} video IDs.",
                        (int)response.StatusCode,
                        videoIds.Count);
                    return durations;
                }

                await using var stream = await response.Content.ReadAsStreamAsync(ct);
                using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct);

                if (doc.RootElement.ValueKind != JsonValueKind.Object ||
                    !doc.RootElement.TryGetProperty("items", out var itemsElem) ||
                    itemsElem.ValueKind != JsonValueKind.Array)
                {
                    return durations;
                }

                foreach (var item in itemsElem.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object) continue;

                    if (!item.TryGetProperty("id", out var idElem) || idElem.ValueKind != JsonValueKind.String)
                    {
                        continue;
                    }

                    string? vid = idElem.GetString()?.Trim();
                    if (string.IsNullOrWhiteSpace(vid)) continue;

                    if (item.TryGetProperty("contentDetails", out var cdElem) &&
                        cdElem.ValueKind == JsonValueKind.Object &&
                        cdElem.TryGetProperty("duration", out var durElem) &&
                        durElem.ValueKind == JsonValueKind.String)
                    {
                        int? parsed = ParseIso8601DurationSeconds(durElem.GetString());
                        if (parsed.HasValue)
                        {
                            durations[vid] = parsed.Value;
                        }
                    }
                }
            }
            catch (Exception ex)
            {
                _logger.LogWarning(ex, "YouTube Data API videos.list (durations) failed; returning search items without duration.");
            }

            return durations;
        }

        public async Task<YouTubeVideoLookupResult> GetVideoMetadataAsync(string videoId, CancellationToken ct = default)
        {
            if (string.IsNullOrWhiteSpace(_apiKey))
            {
                return new YouTubeVideoLookupResult(false, false, null, null, "YouTube API nincs konfigurálva.");
            }

            if (!IsValidVideoId(videoId))
            {
                return new YouTubeVideoLookupResult(false, false, null, HttpStatusCode.BadRequest, "Érvénytelen YouTube VideoId.");
            }

            string trimmedId = videoId.Trim();
            string videosUrl =
                $"{VideosEndpoint}?part=snippet,contentDetails&id={Uri.EscapeDataString(trimmedId)}" +
                $"&key={Uri.EscapeDataString(_apiKey)}";

            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, videosUrl);
                using var response = await SharedHttpClient.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, ct);

                if (!response.IsSuccessStatusCode)
                {
                    string errorSnippet = string.Empty;
                    try
                    {
                        string rawError = await response.Content.ReadAsStringAsync(ct);
                        errorSnippet = ExtractSanitizedApiError(rawError);
                    }
                    catch
                    {
                        // Ignore body read error
                    }

                    _logger.LogWarning(
                        "YouTube Data API videos.list failed with status {StatusCode} for VideoId={VideoId}. Error: {ErrorSnippet}",
                        (int)response.StatusCode,
                        trimmedId,
                        errorSnippet);

                    return new YouTubeVideoLookupResult(
                        false,
                        false,
                        null,
                        response.StatusCode,
                        "A YouTube videó adatainak lekérdezése sikertelen.");
                }

                await using var stream = await response.Content.ReadAsStreamAsync(ct);
                using var doc = await JsonDocument.ParseAsync(stream, cancellationToken: ct);

                if (doc.RootElement.ValueKind != JsonValueKind.Object ||
                    !doc.RootElement.TryGetProperty("items", out var itemsElem) ||
                    itemsElem.ValueKind != JsonValueKind.Array)
                {
                    return new YouTubeVideoLookupResult(true, true, null, HttpStatusCode.OK, null);
                }

                foreach (var item in itemsElem.EnumerateArray())
                {
                    if (item.ValueKind != JsonValueKind.Object) continue;

                    string title = string.Empty;
                    string channelTitle = string.Empty;
                    string? thumbnailUrl = null;
                    int? durationSeconds = null;

                    if (item.TryGetProperty("snippet", out var snippetElem) &&
                        snippetElem.ValueKind == JsonValueKind.Object)
                    {
                        if (snippetElem.TryGetProperty("title", out var titleElem) && titleElem.ValueKind == JsonValueKind.String)
                        {
                            title = WebUtility.HtmlDecode(titleElem.GetString() ?? string.Empty).Trim();
                        }

                        if (snippetElem.TryGetProperty("channelTitle", out var channelElem) && channelElem.ValueKind == JsonValueKind.String)
                        {
                            channelTitle = WebUtility.HtmlDecode(channelElem.GetString() ?? string.Empty).Trim();
                        }

                        thumbnailUrl = ExtractThumbnailUrl(snippetElem);
                    }

                    if (item.TryGetProperty("contentDetails", out var cdElem) &&
                        cdElem.ValueKind == JsonValueKind.Object &&
                        cdElem.TryGetProperty("duration", out var durElem) &&
                        durElem.ValueKind == JsonValueKind.String)
                    {
                        durationSeconds = ParseIso8601DurationSeconds(durElem.GetString());
                    }

                    return new YouTubeVideoLookupResult(
                        true,
                        false,
                        new YouTubeVideoMetadata(
                            trimmedId,
                            title,
                            channelTitle,
                            durationSeconds,
                            FormatDuration(durationSeconds),
                            thumbnailUrl),
                        HttpStatusCode.OK,
                        null);
                }

                return new YouTubeVideoLookupResult(true, true, null, HttpStatusCode.OK, null);
            }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested)
            {
                _logger.LogWarning("YouTube Data API videos.list timed out for VideoId={VideoId}.", trimmedId);
                return new YouTubeVideoLookupResult(false, false, null, null, "YouTube metaadat lekérdezés időtúllépés miatt sikertelen.");
            }
            catch (Exception ex) when (ex is not OperationCanceledException)
            {
                _logger.LogWarning(ex, "YouTube Data API videos.list error for VideoId={VideoId}.", trimmedId);
                return new YouTubeVideoLookupResult(false, false, null, null, "A YouTube videó adatainak lekérdezése sikertelen.");
            }
        }
    }
}
