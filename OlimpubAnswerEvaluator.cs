using System;
using System.Collections.Generic;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace EventJoy.Api
{
    public sealed record SubmittedAnswerItem(int? OptionID, int? MatchOptionID, int? SortIndex, string? TextValue);

    public sealed record QuestionOptionRecord(int Id, string ListType, string Value, int SortIndex);

    public sealed record QuestionCorrectAnswerRecord(int? OptionID, int? MatchOptionID, int? SortIndex, string? TextValue);

    public sealed record AnswerEvaluationResult(bool CorrectFlg, decimal Ratio);

    public sealed record ElapsedTimeResult(bool IsExpired, int ElapsedMs);

    public static class OlimpubAnswerEvaluator
    {
        public const int ExpiryGraceMs = 1000;

        private static readonly Regex MultiWhitespaceRegex = new(@"\s+", RegexOptions.Compiled);

        public static ElapsedTimeResult EvaluateElapsedMs(DateTime utcNow, DateTime answerStartedAtUtc, int timeSec)
        {
            DateTime nowUtc = utcNow.Kind == DateTimeKind.Utc ? utcNow : utcNow.ToUniversalTime();
            DateTime startedUtc = answerStartedAtUtc.Kind switch
            {
                DateTimeKind.Utc => answerStartedAtUtc,
                DateTimeKind.Local => answerStartedAtUtc.ToUniversalTime(),
                _ => DateTime.SpecifyKind(answerStartedAtUtc, DateTimeKind.Utc)
            };

            int maxMs = Math.Max(0, timeSec) * 1000;
            double rawMs = (nowUtc - startedUtc).TotalMilliseconds;

            if (rawMs > maxMs + ExpiryGraceMs)
            {
                return new ElapsedTimeResult(true, maxMs);
            }

            int clamped = (int)Math.Clamp(Math.Round(rawMs), 0, maxMs);
            return new ElapsedTimeResult(false, clamped);
        }

        public static decimal ClampRatio(decimal ratio)
        {
            decimal rounded = Math.Round(ratio, 4, MidpointRounding.AwayFromZero);
            if (rounded < 0.0000m) return 0.0000m;
            if (rounded > 1.0000m) return 1.0000m;
            return rounded;
        }

        /// <summary>
        /// Exact C# port of frontend src/modules/olimpub/freetextMatch.ts (normalizeOpFreetext):
        /// NFD normalize, strip U+0300..U+036F combining marks, lowercase, collapse whitespace, trim.
        /// </summary>
        public static string NormalizeFreetext(string? value)
        {
            if (string.IsNullOrEmpty(value)) return string.Empty;

            string decomposed = value.Normalize(NormalizationForm.FormD);
            var sb = new StringBuilder(decomposed.Length);
            foreach (char c in decomposed)
            {
                if (c >= '\u0300' && c <= '\u036f') continue;
                sb.Append(c);
            }

            string lowered = sb.ToString().ToLowerInvariant();
            return MultiWhitespaceRegex.Replace(lowered, " ").Trim();
        }

        /// <summary>
        /// Exact C# port of frontend src/modules/olimpub/freetextMatch.ts (levenshtein).
        /// </summary>
        public static int Levenshtein(string a, string b)
        {
            if (a == b) return 0;
            if (a.Length == 0) return b.Length;
            if (b.Length == 0) return a.Length;

            var row = new int[b.Length + 1];
            for (int j = 0; j <= b.Length; j++) row[j] = j;

            for (int i = 1; i <= a.Length; i++)
            {
                int prev = i;
                for (int j = 1; j <= b.Length; j++)
                {
                    int cur = a[i - 1] == b[j - 1]
                        ? row[j - 1]
                        : Math.Min(Math.Min(row[j - 1], row[j]), prev) + 1;
                    row[j - 1] = prev;
                    prev = cur;
                }
                row[b.Length] = prev;
            }

            return row[b.Length];
        }

        /// <summary>
        /// Exact C# port of frontend src/modules/olimpub/freetextMatch.ts (matchOpFreetext).
        /// </summary>
        public static bool MatchFreetext(string? raw, IEnumerable<string> synonyms)
        {
            string text = NormalizeFreetext(raw);
            if (string.IsNullOrEmpty(text)) return false;

            foreach (string item in synonyms)
            {
                string syn = NormalizeFreetext(item);
                if (string.IsNullOrEmpty(syn)) continue;
                if (text == syn) return true;

                // 1 karakteres válasz: "3" vs "7" Levenshtein = 1, ne engedjük a fuzzy-t.
                if (text.Length < 2 || syn.Length < 2)
                {
                    if (syn.Split(' ').Any(token => token == text)) return true;
                    continue;
                }

                int dist = Levenshtein(text, syn);
                if (dist <= 1) return true;

                int longest = Math.Max(text.Length, syn.Length);
                if (longest > 0 && 1.0 - (double)dist / longest >= 0.8) return true;

                if (syn.Split(' ').Any(token => token == text)) return true;
            }

            return false;
        }

        public static IReadOnlyList<string> ExtractFreetextSynonyms(
            IEnumerable<QuestionCorrectAnswerRecord> correctAnswers,
            IReadOnlyDictionary<int, QuestionOptionRecord>? optionsById = null)
        {
            var result = new List<string>();
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            void AddPipeSeparated(string? raw)
            {
                if (string.IsNullOrWhiteSpace(raw)) return;
                foreach (string part in raw.Split('|'))
                {
                    string trimmed = part.Trim();
                    if (!string.IsNullOrEmpty(trimmed) && seen.Add(trimmed))
                    {
                        result.Add(trimmed);
                    }
                }
            }

            foreach (var ca in correctAnswers)
            {
                AddPipeSeparated(ca.TextValue);
            }

            if (result.Count == 0 && optionsById != null)
            {
                foreach (var ca in correctAnswers)
                {
                    if (ca.OptionID.HasValue && optionsById.TryGetValue(ca.OptionID.Value, out var opt))
                    {
                        AddPipeSeparated(opt.Value);
                    }
                }
            }

            return result;
        }

        public static AnswerEvaluationResult Evaluate(
            string? typeCode,
            IReadOnlyList<SubmittedAnswerItem> submittedItems,
            IReadOnlyList<QuestionCorrectAnswerRecord> correctAnswers,
            IReadOnlyList<QuestionOptionRecord> options)
        {
            string type = (typeCode ?? string.Empty).Trim().ToLowerInvariant();
            if (submittedItems == null || submittedItems.Count == 0 || correctAnswers == null || correctAnswers.Count == 0)
            {
                return new AnswerEvaluationResult(false, 0.0000m);
            }

            switch (type)
            {
                case "single":
                case "multi":
                {
                    var correctOptionIds = correctAnswers
                        .Where(c => c.OptionID.HasValue)
                        .Select(c => c.OptionID!.Value)
                        .ToHashSet();

                    if (correctOptionIds.Count == 0)
                    {
                        return new AnswerEvaluationResult(false, 0.0000m);
                    }

                    var pickedOptionIds = submittedItems
                        .Where(i => i.OptionID.HasValue)
                        .Select(i => i.OptionID!.Value)
                        .Distinct()
                        .ToList();

                    if (type == "single")
                    {
                        bool singleMatch = pickedOptionIds.Count == 1 && correctOptionIds.Contains(pickedOptionIds[0]);
                        return new AnswerEvaluationResult(singleMatch, singleMatch ? 1.0000m : 0.0000m);
                    }

                    int selectedCorrect = pickedOptionIds.Count(id => correctOptionIds.Contains(id));
                    int selectedWrong = pickedOptionIds.Count(id => !correctOptionIds.Contains(id));
                    decimal ratio = ClampRatio((decimal)(selectedCorrect - selectedWrong) / correctOptionIds.Count);
                    bool isCorrect = selectedCorrect == correctOptionIds.Count && selectedWrong == 0;
                    return new AnswerEvaluationResult(isCorrect, ratio);
                }

                case "order":
                {
                    var correctOrderByOptionId = correctAnswers
                        .Where(c => c.OptionID.HasValue && c.SortIndex.HasValue)
                        .GroupBy(c => c.OptionID!.Value)
                        .ToDictionary(g => g.Key, g => g.First().SortIndex!.Value);

                    if (correctOrderByOptionId.Count == 0)
                    {
                        return new AnswerEvaluationResult(false, 0.0000m);
                    }

                    var seenOptions = new HashSet<int>();
                    var seenPositions = new HashSet<int>();
                    int hits = 0;

                    foreach (var item in submittedItems)
                    {
                        if (!item.OptionID.HasValue || !item.SortIndex.HasValue) continue;
                        if (!seenOptions.Add(item.OptionID.Value)) continue;
                        if (!seenPositions.Add(item.SortIndex.Value)) continue;

                        if (correctOrderByOptionId.TryGetValue(item.OptionID.Value, out int expectedSort)
                            && expectedSort == item.SortIndex.Value)
                        {
                            hits++;
                        }
                    }

                    decimal ratio = ClampRatio((decimal)hits / correctOrderByOptionId.Count);
                    bool isCorrect = hits == correctOrderByOptionId.Count;
                    return new AnswerEvaluationResult(isCorrect, ratio);
                }

                case "match":
                {
                    var correctMatchByOptionId = correctAnswers
                        .Where(c => c.OptionID.HasValue && c.MatchOptionID.HasValue)
                        .GroupBy(c => c.OptionID!.Value)
                        .ToDictionary(g => g.Key, g => g.First().MatchOptionID!.Value);

                    if (correctMatchByOptionId.Count == 0)
                    {
                        return new AnswerEvaluationResult(false, 0.0000m);
                    }

                    var seenOptions = new HashSet<int>();
                    int hits = 0;

                    foreach (var item in submittedItems)
                    {
                        if (!item.OptionID.HasValue || !item.MatchOptionID.HasValue) continue;
                        if (!seenOptions.Add(item.OptionID.Value)) continue;

                        if (correctMatchByOptionId.TryGetValue(item.OptionID.Value, out int expectedMatchId)
                            && expectedMatchId == item.MatchOptionID.Value)
                        {
                            hits++;
                        }
                    }

                    decimal ratio = ClampRatio((decimal)hits / correctMatchByOptionId.Count);
                    bool isCorrect = hits == correctMatchByOptionId.Count;
                    return new AnswerEvaluationResult(isCorrect, ratio);
                }

                case "category":
                {
                    var correctMatchByOptionId = correctAnswers
                        .Where(c => c.OptionID.HasValue && c.MatchOptionID.HasValue)
                        .GroupBy(c => c.OptionID!.Value)
                        .ToDictionary(g => g.Key, g => g.First().MatchOptionID!.Value);

                    if (correctMatchByOptionId.Count == 0)
                    {
                        return new AnswerEvaluationResult(false, 0.0000m);
                    }

                    var rightOptionValueById = (options ?? Array.Empty<QuestionOptionRecord>())
                        .Where(o => string.Equals(o.ListType, "right", StringComparison.OrdinalIgnoreCase))
                        .ToDictionary(o => o.Id, o => (o.Value ?? string.Empty).Trim());

                    var seenOptions = new HashSet<int>();
                    int hits = 0;

                    foreach (var item in submittedItems)
                    {
                        if (!item.OptionID.HasValue || !item.MatchOptionID.HasValue) continue;
                        if (!seenOptions.Add(item.OptionID.Value)) continue;

                        if (!correctMatchByOptionId.TryGetValue(item.OptionID.Value, out int expectedMatchId))
                        {
                            continue;
                        }

                        bool idExact = item.MatchOptionID.Value == expectedMatchId;
                        bool sameCategoryLabel = !idExact
                            && rightOptionValueById.TryGetValue(item.MatchOptionID.Value, out string? submittedCat)
                            && rightOptionValueById.TryGetValue(expectedMatchId, out string? expectedCat)
                            && !string.IsNullOrEmpty(submittedCat)
                            && string.Equals(submittedCat, expectedCat, StringComparison.OrdinalIgnoreCase);

                        if (idExact || sameCategoryLabel)
                        {
                            hits++;
                        }
                    }

                    decimal ratio = ClampRatio((decimal)hits / correctMatchByOptionId.Count);
                    bool isCorrect = hits == correctMatchByOptionId.Count;
                    return new AnswerEvaluationResult(isCorrect, ratio);
                }

                case "freetext":
                {
                    var optionsById = (options ?? Array.Empty<QuestionOptionRecord>())
                        .ToDictionary(o => o.Id);
                    var synonyms = ExtractFreetextSynonyms(correctAnswers, optionsById);
                    string? userText = submittedItems
                        .Select(i => i.TextValue)
                        .FirstOrDefault(t => !string.IsNullOrWhiteSpace(t));

                    bool matched = MatchFreetext(userText, synonyms);
                    return new AnswerEvaluationResult(matched, matched ? 1.0000m : 0.0000m);
                }

                default:
                    return new AnswerEvaluationResult(false, 0.0000m);
            }
        }

        public static List<SubmittedAnswerItem> ParseItems(JsonElement payloadElement)
        {
            var items = new List<SubmittedAnswerItem>();
            if (payloadElement.ValueKind != JsonValueKind.Object) return items;

            if (!TryGetPropertyCaseInsensitive(payloadElement, "Items", out var itemsProp)
                || itemsProp.ValueKind != JsonValueKind.Array)
            {
                return items;
            }

            foreach (var elem in itemsProp.EnumerateArray())
            {
                if (elem.ValueKind != JsonValueKind.Object) continue;
                items.Add(new SubmittedAnswerItem(
                    OptionID: ReadNullableInt(elem, "OptionID"),
                    MatchOptionID: ReadNullableInt(elem, "MatchOptionID"),
                    SortIndex: ReadNullableInt(elem, "SortIndex"),
                    TextValue: ReadNullableString(elem, "TextValue")
                ));
            }

            return items;
        }

        public static int? ResolveEventQuestionId(JsonElement payloadElement)
        {
            if (payloadElement.ValueKind != JsonValueKind.Object) return null;

            return ReadNullableInt(payloadElement, "EventQuestionID")
                ?? ReadNullableInt(payloadElement, "ExtraQuestionId")
                ?? ReadNullableInt(payloadElement, "ExtraQuestionID")
                ?? ReadNullableInt(payloadElement, "QuestionID")
                ?? ReadNullableInt(payloadElement, "QuestionId");
        }

        private static bool TryGetPropertyCaseInsensitive(JsonElement obj, string name, out JsonElement value)
        {
            if (obj.TryGetProperty(name, out value)) return true;
            foreach (var prop in obj.EnumerateObject())
            {
                if (string.Equals(prop.Name, name, StringComparison.OrdinalIgnoreCase))
                {
                    value = prop.Value;
                    return true;
                }
            }
            value = default;
            return false;
        }

        private static int? ReadNullableInt(JsonElement obj, string name)
        {
            if (!TryGetPropertyCaseInsensitive(obj, name, out var prop)) return null;
            if (prop.ValueKind == JsonValueKind.Number && prop.TryGetInt32(out int num)) return num;
            if (prop.ValueKind == JsonValueKind.String && int.TryParse(prop.GetString(), out int parsed)) return parsed;
            return null;
        }

        private static string? ReadNullableString(JsonElement obj, string name)
        {
            if (!TryGetPropertyCaseInsensitive(obj, name, out var prop)) return null;
            if (prop.ValueKind == JsonValueKind.String) return prop.GetString();
            if (prop.ValueKind == JsonValueKind.Number || prop.ValueKind == JsonValueKind.True || prop.ValueKind == JsonValueKind.False)
            {
                return prop.ToString();
            }
            return null;
        }
    }
}
