using System;
using System.Collections.Generic;
using System.Linq;
using System.Text.Json;

namespace EventJoy.Api
{
    public sealed class QuestionOptionItem
    {
        public int id { get; set; }
        public string ListType { get; set; } = string.Empty;
        public string Value { get; set; } = string.Empty;
        public int SortIndex { get; set; }
    }

    public sealed record PreparedQuestionOptions(
        List<QuestionOptionItem> Options,
        List<string> Answers,
        List<string> Matches,
        List<string> Categories
    );

    public static class OlimpubOptionShuffler
    {
        public static bool RequiresServerShuffle(string? typeCode)
        {
            string type = (typeCode ?? string.Empty).Trim().ToLowerInvariant();
            return type == "order" || type == "match" || type == "category";
        }

        public static List<T> DeterministicShuffle<T>(IReadOnlyList<T> items, long eventId, long questionId, uint salt = 0)
        {
            var list = new List<T>(items);
            if (list.Count <= 1) return list;

            ulong state = unchecked(
                (ulong)eventId * 0x9E3779B97F4A7C15UL
                ^ (ulong)questionId * 0xBF58476D1CE4E5B9UL
                ^ (ulong)salt * 0x94D049BB133111EBUL
                ^ 0x517CC1B727220A95UL);

            for (int i = list.Count - 1; i > 0; i--)
            {
                state = NextUInt64(state);
                int j = (int)(state % (ulong)(i + 1));
                (list[i], list[j]) = (list[j], list[i]);
            }

            return list;
        }

        private static ulong NextUInt64(ulong x)
        {
            x = unchecked(x + 0x9E3779B97F4A7C15UL);
            x = unchecked((x ^ (x >> 30)) * 0xBF58476D1CE4E5B9UL);
            x = unchecked((x ^ (x >> 27)) * 0x94D049BB133111EBUL);
            return x ^ (x >> 31);
        }

        public static List<QuestionOptionItem> ParseOptions(JsonElement optionsArray)
        {
            var result = new List<QuestionOptionItem>();
            if (optionsArray.ValueKind != JsonValueKind.Array) return result;

            int fallbackIndex = 1;
            foreach (var opt in optionsArray.EnumerateArray())
            {
                if (opt.ValueKind != JsonValueKind.Object) continue;

                int id = 0;
                if (opt.TryGetProperty("id", out var idProp) && idProp.TryGetInt32(out int parsedId))
                {
                    id = parsedId;
                }
                else if (opt.TryGetProperty("OptionID", out var optIdProp) && optIdProp.TryGetInt32(out int parsedOptId))
                {
                    id = parsedOptId;
                }

                int sortIndex = fallbackIndex++;
                if (opt.TryGetProperty("SortIndex", out var idxProp) && idxProp.TryGetInt32(out int parsedIdx))
                {
                    sortIndex = parsedIdx;
                }

                string listType = opt.TryGetProperty("ListType", out var ltProp) ? ltProp.GetString() ?? string.Empty : string.Empty;
                string value = opt.TryGetProperty("Value", out var valProp) ? valProp.GetString() ?? string.Empty : string.Empty;

                result.Add(new QuestionOptionItem
                {
                    id = id,
                    ListType = listType,
                    Value = value,
                    SortIndex = sortIndex
                });
            }

            return result
                .OrderBy(o => o.SortIndex)
                .ThenBy(o => o.id)
                .ToList();
        }

        public static PreparedQuestionOptions PrepareNonPrivilegedOptions(
            IReadOnlyList<QuestionOptionItem> rawOptions,
            string? typeCode,
            long eventId,
            long questionId)
        {
            string type = (typeCode ?? "single").Trim().ToLowerInvariant();
            if (type == "freetext" || type == "no_options" || rawOptions == null || rawOptions.Count == 0)
            {
                return new PreparedQuestionOptions(
                    new List<QuestionOptionItem>(),
                    new List<string>(),
                    new List<string>(),
                    new List<string>());
            }

            var canonical = rawOptions
                .OrderBy(o => o.SortIndex)
                .ThenBy(o => o.id)
                .ToList();

            var lefts = canonical
                .Where(o => string.Equals(o.ListType, "left", StringComparison.OrdinalIgnoreCase)
                         || string.Equals(o.ListType, "options", StringComparison.OrdinalIgnoreCase))
                .ToList();

            var rights = canonical
                .Where(o => string.Equals(o.ListType, "right", StringComparison.OrdinalIgnoreCase))
                .ToList();

            var others = canonical
                .Where(o => !string.Equals(o.ListType, "left", StringComparison.OrdinalIgnoreCase)
                         && !string.Equals(o.ListType, "options", StringComparison.OrdinalIgnoreCase)
                         && !string.Equals(o.ListType, "right", StringComparison.OrdinalIgnoreCase))
                .ToList();

            if (type == "order")
            {
                lefts = DeterministicShuffle(lefts, eventId, questionId, salt: 1);
            }
            else if (type == "match")
            {
                lefts = DeterministicShuffle(lefts, eventId, questionId, salt: 1);
                rights = DeterministicShuffle(rights, eventId, questionId, salt: 2);
            }
            else if (type == "category")
            {
                lefts = DeterministicShuffle(lefts, eventId, questionId, salt: 1);

                // Deduplicate right options by category label so item counts per category are not leaked,
                // while retaining a valid DB OptionID per category for buildOpAnswerItems.
                var seenCategories = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var uniqueRights = new List<QuestionOptionItem>();
                foreach (var r in rights)
                {
                    string trimmed = (r.Value ?? string.Empty).Trim();
                    if (string.IsNullOrEmpty(trimmed)) continue;
                    if (seenCategories.Add(trimmed))
                    {
                        uniqueRights.Add(r);
                    }
                }
                rights = DeterministicShuffle(uniqueRights, eventId, questionId, salt: 2);
            }

            bool reindexSort = RequiresServerShuffle(type);
            var outOptions = new List<QuestionOptionItem>(lefts.Count + rights.Count + others.Count);
            var answers = new List<string>(lefts.Count);
            var matches = new List<string>(rights.Count);
            var categories = new List<string>();

            for (int i = 0; i < lefts.Count; i++)
            {
                var item = lefts[i];
                outOptions.Add(new QuestionOptionItem
                {
                    id = item.id,
                    ListType = item.ListType,
                    Value = item.Value,
                    SortIndex = reindexSort ? (i + 1) : item.SortIndex
                });
                answers.Add(item.Value);
            }

            for (int i = 0; i < rights.Count; i++)
            {
                var item = rights[i];
                outOptions.Add(new QuestionOptionItem
                {
                    id = item.id,
                    ListType = item.ListType,
                    Value = item.Value,
                    SortIndex = reindexSort ? (i + 1) : item.SortIndex
                });
                matches.Add(item.Value);

                if (type == "category" && !string.IsNullOrWhiteSpace(item.Value)
                    && !categories.Any(c => string.Equals(c, item.Value, StringComparison.OrdinalIgnoreCase)))
                {
                    categories.Add(item.Value);
                }
            }

            foreach (var item in others)
            {
                outOptions.Add(new QuestionOptionItem
                {
                    id = item.id,
                    ListType = item.ListType,
                    Value = item.Value,
                    SortIndex = item.SortIndex
                });
            }

            return new PreparedQuestionOptions(outOptions, answers, matches, categories);
        }
    }
}
