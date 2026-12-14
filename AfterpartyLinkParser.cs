using System;
using System.Text.RegularExpressions;

namespace EventJoy.Api
{
    public sealed record ParsedMusicLink(
        string SourceType,
        string? SpotifyTrackId,
        string? YouTubeVideoId);

    /// <summary>
    /// Phase-1 deterministic URL parser for Spotify track links and YouTube / YouTube Music links.
    /// Does not call any external Spotify or YouTube APIs.
    /// </summary>
    public static class AfterpartyLinkParser
    {
        private static readonly Regex SpotifyTrackRegex = new(
            @"(?:https?://(?:open\.|play\.)?spotify\.com/(?:intl-[a-z0-9-]+/)?track/|spotify:track:)([A-Za-z0-9]{15,32})(?=[/?#&\s]|$)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex YouTubeWatchRegex = new(
            @"https?://(?:www\.|m\.|music\.)?youtube\.com/watch\?(?:[^\s&#]*&)*v=([A-Za-z0-9_-]{11})(?=[&#\s]|$)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        private static readonly Regex YouTubeShortOrEmbedRegex = new(
            @"https?://(?:youtu\.be/|(?:www\.|m\.|music\.)?youtube\.com/(?:shorts|embed|live)/)([A-Za-z0-9_-]{11})(?=[/?#&\s]|$)",
            RegexOptions.IgnoreCase | RegexOptions.Compiled);

        public static ParsedMusicLink Parse(string? input)
        {
            if (string.IsNullOrWhiteSpace(input))
            {
                return new ParsedMusicLink("Text", null, null);
            }

            string trimmed = input.Trim();

            var spotifyMatch = SpotifyTrackRegex.Match(trimmed);
            if (spotifyMatch.Success)
            {
                return new ParsedMusicLink("Spotify", spotifyMatch.Groups[1].Value, null);
            }

            var ytWatchMatch = YouTubeWatchRegex.Match(trimmed);
            if (ytWatchMatch.Success)
            {
                return new ParsedMusicLink("YouTube", null, ytWatchMatch.Groups[1].Value);
            }

            var ytShortMatch = YouTubeShortOrEmbedRegex.Match(trimmed);
            if (ytShortMatch.Success)
            {
                return new ParsedMusicLink("YouTube", null, ytShortMatch.Groups[1].Value);
            }

            return new ParsedMusicLink("Text", null, null);
        }
    }
}
