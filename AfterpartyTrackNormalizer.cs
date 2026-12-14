using System;
using System.Collections.Generic;
using System.Globalization;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Data.SqlClient;

namespace EventJoy.Api
{
    /// <summary>
    /// Shared track/query normalization and duplicate matching ("AlreadyOn": "Setlist" | "Wishlist" | null)
    /// aligned with SQL [AP].[fnNormalizeText] and [AP].[fnNormalizeTrackKey].
    /// </summary>
    public static class AfterpartyTrackNormalizer
    {
        private static readonly Regex MultiSpaceRegex = new(@"\s+", RegexOptions.Compiled);
        private static readonly Regex ScriptStyleTagRegex = new(@"<(script|style)\b[^>]*>[\s\S]*?</\1>", RegexOptions.IgnoreCase | RegexOptions.Compiled);
        private static readonly Regex HtmlTagRegex = new(@"<[^>]*>", RegexOptions.Compiled);

        /// <summary>
        /// Sanitizes user-supplied text (e.g. wish Title/Artist, search queries):
        /// strips HTML tags/script blocks, removes control characters, collapses whitespace, and trims.
        /// </summary>
        public static string? SanitizeInputText(string? input)
        {
            if (string.IsNullOrWhiteSpace(input))
            {
                return null;
            }

            string noScripts = ScriptStyleTagRegex.Replace(input, string.Empty);
            string noHtml = HtmlTagRegex.Replace(noScripts, string.Empty);

            var sb = new StringBuilder(noHtml.Length);
            foreach (char ch in noHtml)
            {
                if (ch == '\r' || ch == '\n' || ch == '\t')
                {
                    sb.Append(' ');
                }
                else if (!char.IsControl(ch))
                {
                    sb.Append(ch);
                }
            }

            string collapsed = MultiSpaceRegex.Replace(sb.ToString(), " ").Trim();
            return string.IsNullOrEmpty(collapsed) ? null : collapsed;
        }

        private static readonly Regex TrailingTagRegex = new(
            @"\s*[\(\[](?:official\s+(?:music\s+)?video|official\s+audio|official\s+lyric(?:s)?\s+video|official\s+visualizer|music\s+video|lyric(?:s)?\s+video|lyrics?|audio|video|visualizer|hd|hq|4k|uhd|remastered(?:\s+\d{4})?)[\)\]]\s*$",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        public static string StripCommonTags(string? input)
        {
            if (string.IsNullOrWhiteSpace(input))
            {
                return string.Empty;
            }

            string cleaned = input.Trim();
            for (int i = 0; i < 3; i++)
            {
                string next = TrailingTagRegex.Replace(cleaned, string.Empty).Trim();
                if (string.IsNullOrWhiteSpace(next) || string.Equals(next, cleaned, StringComparison.Ordinal))
                {
                    break;
                }
                cleaned = next;
            }

            return cleaned;
        }

        /// <summary>
        /// Normalizes a YouTube search query for 24h caching (trim, collapse whitespace, lowercase).
        /// </summary>
        public static string NormalizeSearchQuery(string? query)
        {
            if (string.IsNullOrWhiteSpace(query))
            {
                return string.Empty;
            }

            return MultiSpaceRegex.Replace(query.Trim(), " ").ToLowerInvariant();
        }

        /// <summary>
        /// Folds Hungarian &amp; Latin diacritics, strips apostrophes and non-alphanumeric punctuation,
        /// collapses spaces and lowercases. Matches SQL [AP].[fnNormalizeText].
        /// </summary>
        public static string NormalizeText(string? input)
        {
            if (string.IsNullOrWhiteSpace(input))
            {
                return string.Empty;
            }

            string cleaned = StripCommonTags(input)
                .Replace("'", string.Empty)
                .Replace("\u2019", string.Empty)
                .Replace("`", string.Empty)
                .ToLowerInvariant();

            string decomposed = cleaned.Normalize(NormalizationForm.FormD);
            var sb = new StringBuilder(decomposed.Length);
            bool lastWasSpace = true;

            foreach (char ch in decomposed)
            {
                var cat = CharUnicodeInfo.GetUnicodeCategory(ch);
                if (cat == UnicodeCategory.NonSpacingMark)
                {
                    continue;
                }

                char mapped = ch switch
                {
                    'đ' => 'd',
                    'ł' => 'l',
                    _ => ch
                };

                if ((mapped >= 'a' && mapped <= 'z') || (mapped >= '0' && mapped <= '9'))
                {
                    sb.Append(mapped);
                    lastWasSpace = false;
                }
                else if (!lastWasSpace)
                {
                    sb.Append(' ');
                    lastWasSpace = true;
                }
            }

            return sb.ToString().Trim();
        }

        public static string NormalizeTrackKey(string? artist, string? title)
        {
            string na = NormalizeText(artist);
            string nt = NormalizeText(title);

            if (!string.IsNullOrEmpty(na) && !string.IsNullOrEmpty(nt))
            {
                return $"{na}|{nt}";
            }

            return !string.IsNullOrEmpty(nt) ? nt : na;
        }

        public static string NormalizeFlat(string? artist, string? title)
        {
            string combined = string.IsNullOrWhiteSpace(artist)
                ? (title ?? string.Empty)
                : string.IsNullOrWhiteSpace(title)
                    ? artist
                    : $"{artist} {title}";
            return NormalizeText(combined);
        }

        public sealed class SessionListingSnapshot
        {
            public HashSet<string> SetlistYouTubeIds { get; } = new(StringComparer.Ordinal);
            public HashSet<string> SetlistSpotifyIds { get; } = new(StringComparer.Ordinal);
            public HashSet<long> SetlistTrackIds { get; } = new();
            public HashSet<long> SetlistCatalogTrackIds { get; } = new();
            public HashSet<string> SetlistNormKeys { get; } = new(StringComparer.Ordinal);
            public HashSet<string> SetlistNormFlats { get; } = new(StringComparer.Ordinal);
            public HashSet<string> SetlistNormTitles { get; } = new(StringComparer.Ordinal);
            public HashSet<string> SetlistArtistlessNormTitles { get; } = new(StringComparer.Ordinal);

            public HashSet<string> WishlistYouTubeIds { get; } = new(StringComparer.Ordinal);
            public HashSet<string> WishlistSpotifyIds { get; } = new(StringComparer.Ordinal);
            public HashSet<string> WishlistExternalIds { get; } = new(StringComparer.OrdinalIgnoreCase);
            public HashSet<long> WishlistTrackIds { get; } = new();
            public HashSet<long> WishlistCatalogTrackIds { get; } = new();
            public HashSet<string> WishlistNormKeys { get; } = new(StringComparer.Ordinal);
            public HashSet<string> WishlistNormFlats { get; } = new(StringComparer.Ordinal);
            public HashSet<string> WishlistNormTitles { get; } = new(StringComparer.Ordinal);
            public HashSet<string> WishlistArtistlessNormTitles { get; } = new(StringComparer.Ordinal);

            public string? ResolveAlreadyOn(
                string? youTubeVideoId = null,
                string? spotifyTrackId = null,
                long? trackId = null,
                long? catalogTrackId = null,
                string? artist = null,
                string? title = null,
                string? externalId = null)
            {
                string? yt = string.IsNullOrWhiteSpace(youTubeVideoId) ? null : youTubeVideoId.Trim();
                string? sp = string.IsNullOrWhiteSpace(spotifyTrackId) ? null : spotifyTrackId.Trim();
                string? ext = string.IsNullOrWhiteSpace(externalId) ? null : externalId.Trim();
                bool hasArtist = !string.IsNullOrWhiteSpace(artist);
                string normTitle = NormalizeText(title);
                string normKey = NormalizeTrackKey(artist, title);
                string normRevKey = (hasArtist && !string.IsNullOrWhiteSpace(title))
                    ? NormalizeTrackKey(title, artist)
                    : string.Empty;
                string normFlat = NormalizeFlat(artist, title);

                if (MatchesSet(
                        SetlistYouTubeIds, SetlistSpotifyIds, null, SetlistTrackIds, SetlistCatalogTrackIds,
                        SetlistNormKeys, SetlistNormFlats, SetlistNormTitles, SetlistArtistlessNormTitles,
                        yt, sp, ext, trackId, catalogTrackId, normKey, normRevKey, normFlat, normTitle, hasArtist))
                {
                    return "Setlist";
                }

                if (MatchesSet(
                        WishlistYouTubeIds, WishlistSpotifyIds, WishlistExternalIds, WishlistTrackIds, WishlistCatalogTrackIds,
                        WishlistNormKeys, WishlistNormFlats, WishlistNormTitles, WishlistArtistlessNormTitles,
                        yt, sp, ext, trackId, catalogTrackId, normKey, normRevKey, normFlat, normTitle, hasArtist))
                {
                    return "Wishlist";
                }

                return null;
            }

            private static bool MatchesSet(
                HashSet<string> ytIds,
                HashSet<string> spIds,
                HashSet<string>? extIds,
                HashSet<long> trackIds,
                HashSet<long> catIds,
                HashSet<string> normKeys,
                HashSet<string> normFlats,
                HashSet<string> normTitles,
                HashSet<string> artistlessNormTitles,
                string? yt,
                string? sp,
                string? ext,
                long? trackId,
                long? catalogTrackId,
                string normKey,
                string normRevKey,
                string normFlat,
                string normTitle,
                bool hasArtist)
            {
                if (yt != null && ytIds.Contains(yt)) return true;
                if (sp != null && spIds.Contains(sp)) return true;
                if (ext != null && extIds != null && extIds.Contains(ext)) return true;
                if (trackId.HasValue && trackIds.Contains(trackId.Value)) return true;
                if (catalogTrackId.HasValue && catIds.Contains(catalogTrackId.Value)) return true;
                if (!string.IsNullOrEmpty(normKey) && normKeys.Contains(normKey)) return true;
                if (!string.IsNullOrEmpty(normRevKey) && normKeys.Contains(normRevKey)) return true;
                if (normFlat.Length >= 4 && normFlats.Contains(normFlat)) return true;
                if (!hasArtist && normTitle.Length >= 4 && normTitles.Contains(normTitle)) return true;
                if (hasArtist && normTitle.Length >= 4 && artistlessNormTitles.Contains(normTitle)) return true;
                return false;
            }
        }

        public static async Task<SessionListingSnapshot> LoadSessionListingSnapshotAsync(
            SqlConnection conn,
            long eventId,
            CancellationToken ct)
        {
            var snapshot = new SessionListingSnapshot();

            const string sql = @"
DECLARE @SessionId BIGINT = NULL;
SELECT TOP 1 @SessionId = s.Id
FROM [AP].[AfterpartySessions] s
WHERE s.EventId = @EventID
  AND s.Status IN (N'Draft', N'Active', N'Paused')
ORDER BY s.Id DESC;

IF @SessionId IS NULL
    RETURN;

SELECT
    si.TrackId,
    t.CatalogTrackId,
    NULLIF(LTRIM(RTRIM(t.YouTubeVideoId)), N'') AS YouTubeVideoId,
    NULLIF(LTRIM(RTRIM(t.SpotifyTrackId)), N'') AS SpotifyTrackId,
    t.Artist,
    t.Title
FROM [AP].[SetlistItems] si
INNER JOIN [AP].[Tracks] t ON t.Id = si.TrackId
WHERE si.SessionId = @SessionId
  AND si.Status IN (N'Playing', N'Queued', N'Held');

SELECT
    w.TrackId,
    COALESCE(w.CatalogTrackId, t.CatalogTrackId) AS CatalogTrackId,
    COALESCE(NULLIF(LTRIM(RTRIM(w.YouTubeVideoId)), N''), NULLIF(LTRIM(RTRIM(t.YouTubeVideoId)), N'')) AS YouTubeVideoId,
    COALESCE(NULLIF(LTRIM(RTRIM(w.SpotifyTrackId)), N''), NULLIF(LTRIM(RTRIM(t.SpotifyTrackId)), N'')) AS SpotifyTrackId,
    COALESCE(t.Artist, w.Artist) AS Artist,
    COALESCE(t.Title, w.Title) AS Title,
    w.RawQuery,
    NULLIF(LTRIM(RTRIM(w.ExternalId)), N'') AS ExternalId
FROM [AP].[Wishes] w
LEFT JOIN [AP].[Tracks] t ON t.Id = w.TrackId
WHERE w.SessionId = @SessionId
  AND w.Status = N'Pending';";

            using var cmd = new SqlCommand(sql, conn);
            cmd.Parameters.AddWithValue("@EventID", eventId);

            using var reader = await cmd.ExecuteReaderAsync(ct);

            // RS1: Setlist items
            if (reader.FieldCount > 0)
            {
                while (await reader.ReadAsync(ct))
                {
                    if (!reader.IsDBNull(0)) snapshot.SetlistTrackIds.Add(Convert.ToInt64(reader.GetValue(0)));
                    if (!reader.IsDBNull(1)) snapshot.SetlistCatalogTrackIds.Add(Convert.ToInt64(reader.GetValue(1)));
                    if (!reader.IsDBNull(2)) snapshot.SetlistYouTubeIds.Add(reader.GetString(2));
                    if (!reader.IsDBNull(3)) snapshot.SetlistSpotifyIds.Add(reader.GetString(3));

                    string? artist = reader.IsDBNull(4) ? null : reader.GetString(4);
                    string? title = reader.IsDBNull(5) ? null : reader.GetString(5);
                    string nk = NormalizeTrackKey(artist, title);
                    if (!string.IsNullOrEmpty(nk)) snapshot.SetlistNormKeys.Add(nk);
                    string nf = NormalizeFlat(artist, title);
                    if (nf.Length >= 4) snapshot.SetlistNormFlats.Add(nf);
                    string nt = NormalizeText(title);
                    if (nt.Length >= 4)
                    {
                        snapshot.SetlistNormTitles.Add(nt);
                        if (string.IsNullOrWhiteSpace(artist))
                        {
                            snapshot.SetlistArtistlessNormTitles.Add(nt);
                        }
                    }
                }
            }

            // RS2: Pending wishes
            if (await reader.NextResultAsync(ct) && reader.FieldCount > 0)
            {
                while (await reader.ReadAsync(ct))
                {
                    if (!reader.IsDBNull(0)) snapshot.WishlistTrackIds.Add(Convert.ToInt64(reader.GetValue(0)));
                    if (!reader.IsDBNull(1)) snapshot.WishlistCatalogTrackIds.Add(Convert.ToInt64(reader.GetValue(1)));
                    if (!reader.IsDBNull(2)) snapshot.WishlistYouTubeIds.Add(reader.GetString(2));
                    if (!reader.IsDBNull(3)) snapshot.WishlistSpotifyIds.Add(reader.GetString(3));

                    string? artist = reader.IsDBNull(4) ? null : reader.GetString(4);
                    string? title = reader.IsDBNull(5) ? null : reader.GetString(5);
                    string? rawQuery = reader.IsDBNull(6) ? null : reader.GetString(6);
                    string? externalId = reader.FieldCount > 7 && !reader.IsDBNull(7) ? reader.GetString(7) : null;
                    if (!string.IsNullOrWhiteSpace(externalId))
                    {
                        snapshot.WishlistExternalIds.Add(externalId);
                    }

                    if (string.IsNullOrWhiteSpace(title) && !string.IsNullOrWhiteSpace(rawQuery) &&
                        !rawQuery.StartsWith("http", StringComparison.OrdinalIgnoreCase) &&
                        !rawQuery.StartsWith("spotify:", StringComparison.OrdinalIgnoreCase))
                    {
                        var (pa, pt) = AfterpartyYouTubeResolver.ParseArtistAndTitle(rawQuery);
                        if (string.IsNullOrWhiteSpace(artist)) artist = pa;
                        title = pt;
                    }

                    string nk = NormalizeTrackKey(artist, title);
                    if (!string.IsNullOrEmpty(nk)) snapshot.WishlistNormKeys.Add(nk);
                    string nf = NormalizeFlat(artist, title);
                    if (nf.Length >= 4) snapshot.WishlistNormFlats.Add(nf);
                    else if (!string.IsNullOrWhiteSpace(rawQuery) &&
                             !rawQuery.StartsWith("http", StringComparison.OrdinalIgnoreCase) &&
                             !rawQuery.StartsWith("spotify:", StringComparison.OrdinalIgnoreCase))
                    {
                        string rawNorm = NormalizeText(rawQuery);
                        if (rawNorm.Length >= 4) snapshot.WishlistNormFlats.Add(rawNorm);
                    }

                    string nt = NormalizeText(title);
                    if (nt.Length >= 4)
                    {
                        snapshot.WishlistNormTitles.Add(nt);
                        if (string.IsNullOrWhiteSpace(artist))
                        {
                            snapshot.WishlistArtistlessNormTitles.Add(nt);
                        }
                    }
                }
            }

            return snapshot;
        }
    }
}
