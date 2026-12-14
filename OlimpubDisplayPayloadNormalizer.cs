using System;
using System.Collections.Generic;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace EventJoy.Api
{
    public static class OlimpubDisplayPayloadNormalizer
    {
        private static readonly HashSet<string> CanonicalDisplayActions = new(StringComparer.OrdinalIgnoreCase)
        {
            "Op.ShowLobby",
            "Op.ShowTopics",
            "Op.ShowDraw",
            "Op.ShowLeaderboard",
            "Op.ShowInterlude",
            "Op.CastDisplay"
        };

        public static bool IsDisplayAction(string? eventName)
        {
            return !string.IsNullOrEmpty(eventName) && CanonicalDisplayActions.Contains(eventName);
        }

        public static string CanonicalizePingPayload(string eventName, string payloadJson)
        {
            if (!IsDisplayAction(eventName) || string.IsNullOrWhiteSpace(payloadJson))
            {
                return payloadJson;
            }

            try
            {
                var root = JsonNode.Parse(payloadJson) as JsonObject;
                if (root == null) return payloadJson;

                CanonicalizeObject(root);
                if (root["Payload"] is JsonObject inner)
                {
                    CanonicalizeObject(inner);
                }

                return root.ToJsonString();
            }
            catch
            {
                return payloadJson;
            }
        }

        public static JsonElement CanonicalizeElement(JsonElement element)
        {
            if (element.ValueKind != JsonValueKind.Object) return element;

            try
            {
                var obj = JsonNode.Parse(element.GetRawText()) as JsonObject;
                if (obj == null) return element;

                CanonicalizeObject(obj);

                using var doc = JsonDocument.Parse(obj.ToJsonString());
                return doc.RootElement.Clone();
            }
            catch
            {
                return element;
            }
        }

        private static void CanonicalizeObject(JsonObject obj)
        {
            PromoteAndStripAliases(obj, "RoundID", new[] { "RoundId", "roundId" });
            PromoteAndStripAliases(obj, "EventQuestionID", new[] { "EventQuestionId", "QuestionId" });
            PromoteAndStripAliases(obj, "ClockLeftMs", new[] { "clockLeftMs", "LeftMs", "leftMs" });
            PromoteAndStripAliases(obj, "MosaicTipName", new[] { "mosaicTipName", "TipName", "tipName", "Nickname", "nickname" });
            PromoteAndStripAliases(obj, "MosaicTipTeam", new[] { "mosaicTipTeam", "TipTeam", "tipTeam", "TeamName", "teamName" });
            CanonicalizeMosaicOutTeamIds(obj);
            CanonicalizeNext(obj);
            CanonicalizeTopicsArray(obj);
            CanonicalizeInterludeStats(obj);
        }

        private static void PromoteAndStripAliases(JsonObject obj, string canonicalKey, string[] aliases)
        {
            bool hasCanonical = obj.TryGetPropertyValue(canonicalKey, out var existingCanonical) && existingCanonical != null;
            JsonNode? promoted = null;

            foreach (var alias in aliases)
            {
                if (obj.TryGetPropertyValue(alias, out var aliasVal))
                {
                    if (!hasCanonical && promoted == null && aliasVal != null)
                    {
                        promoted = aliasVal.DeepClone();
                    }
                    obj.Remove(alias);
                }
            }

            if (!hasCanonical && promoted != null)
            {
                obj[canonicalKey] = promoted;
            }
        }

        private static void CanonicalizeMosaicOutTeamIds(JsonObject obj)
        {
            bool hasCanonical = obj.TryGetPropertyValue("MosaicOutTeamIds", out var canonicalNode);
            bool hasAlias = obj.TryGetPropertyValue("mosaicOutTeamIds", out var aliasNode);

            if (!hasCanonical && !hasAlias) return;

            JsonNode? source = canonicalNode ?? aliasNode;
            obj.Remove("mosaicOutTeamIds");

            if (source == null)
            {
                obj.Remove("MosaicOutTeamIds");
                return;
            }

            obj["MosaicOutTeamIds"] = NormalizeToJsonArray(source);
        }

        private static JsonArray NormalizeToJsonArray(JsonNode source)
        {
            if (source is JsonArray existingArr)
            {
                return (JsonArray)existingArr.DeepClone();
            }

            var result = new JsonArray();
            if (source is JsonValue val && val.TryGetValue<string>(out var str))
            {
                string trimmed = (str ?? string.Empty).Trim();
                if (trimmed.Length == 0) return result;

                if (trimmed.StartsWith("[", StringComparison.Ordinal))
                {
                    try
                    {
                        if (JsonNode.Parse(trimmed) is JsonArray parsedArr)
                        {
                            return parsedArr;
                        }
                    }
                    catch
                    {
                        // Fall through to comma-separated parsing
                    }
                }

                foreach (var part in trimmed.Split(',', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
                {
                    if (int.TryParse(part, out int id))
                    {
                        result.Add(id);
                    }
                }
            }

            return result;
        }

        private static void CanonicalizeNext(JsonObject obj)
        {
            bool hasCanonical = obj.TryGetPropertyValue("Next", out var nextNode) && nextNode is JsonObject;
            bool hasAlias = obj.TryGetPropertyValue("next", out var aliasNode);

            if (!hasCanonical && !hasAlias) return;

            JsonObject? src = hasCanonical
                ? nextNode as JsonObject
                : aliasNode as JsonObject;

            obj.Remove("next");

            if (src == null) return;

            var canonical = new JsonObject();

            JsonNode? eqIdNode = GetFirstNonNull(src, "EventQuestionID", "EventQuestionId", "eventQuestionId", "ExtraQuestionID", "ExtraQuestionId", "extraQuestionId");
            if (eqIdNode != null) canonical["EventQuestionID"] = eqIdNode.DeepClone();

            JsonNode? extraQIdNode = GetFirstNonNull(src, "ExtraQuestionID", "ExtraQuestionId", "extraQuestionId");
            if (extraQIdNode != null) canonical["ExtraQuestionID"] = extraQIdNode.DeepClone();

            JsonNode? noNode = GetFirstNonNull(src, "No", "no");
            if (noNode != null) canonical["No"] = noNode.DeepClone();

            JsonNode? totalNode = GetFirstNonNull(src, "Total", "total");
            if (totalNode != null) canonical["Total"] = totalNode.DeepClone();

            JsonNode? typeCodeNode = GetFirstNonNull(src, "TypeCode", "typeCode", "Type", "type");
            if (typeCodeNode != null) canonical["TypeCode"] = typeCodeNode.DeepClone();

            JsonNode? typeLabelNode = GetFirstNonNull(src, "TypeLabel", "typeLabel", "Label", "label");
            if (typeLabelNode != null) canonical["TypeLabel"] = typeLabelNode.DeepClone();

            if (canonical.Count > 0)
            {
                obj["Next"] = canonical;
            }
            else
            {
                obj.Remove("Next");
            }
        }

        private static void CanonicalizeTopicsArray(JsonObject obj)
        {
            if (obj["Topics"] is not JsonArray topics) return;

            foreach (var item in topics)
            {
                if (item is JsonObject topicObj)
                {
                    PromoteAndStripAliases(topicObj, "RoundID", new[] { "RoundId", "roundId" });
                }
            }
        }

        private static void CanonicalizeInterludeStats(JsonObject obj)
        {
            PromoteAndStripAliases(obj, "Kind", new[] { "kind" });
            PromoteAndStripAliases(obj, "ExtraQuestionID", new[] { "ExtraQuestionId", "extraQuestionId" });
            PromoteAndStripAliases(obj, "FastestRecordBroken", new[] { "fastestRecordBroken" });
            PromoteAndStripAliases(obj, "CorrectAnswerText", new[] { "correctAnswerText" });
            PromoteAndStripAliases(obj, "ShowCorrect", new[] { "showCorrect" });
            PromoteAndStripAliases(obj, "FastestElapsedSec", new[] { "fastestElapsedSec" });
            PromoteAndStripAliases(obj, "FastestElapsedMs", new[] { "fastestElapsedMs" });
            PromoteAndStripAliases(obj, "FastestNickname", new[] { "fastestNickname" });
            PromoteAndStripAliases(obj, "FastestTeamName", new[] { "fastestTeamName" });
            PromoteAndStripAliases(obj, "Fastest", new[] { "fastest" });
            PromoteAndStripAliases(obj, "Now", new[] { "now" });
            PromoteAndStripAliases(obj, "AllTime", new[] { "allTime", "all_time" });

            if (obj["Fastest"] is JsonObject fastestObj)
            {
                CanonicalizeFastestObject(fastestObj);
            }

            if (obj["Now"] is JsonObject nowObj)
            {
                CanonicalizeStatBlock(nowObj);
            }

            if (obj["AllTime"] is JsonObject allTimeObj)
            {
                CanonicalizeStatBlock(allTimeObj);
            }
        }

        private static void CanonicalizeStatBlock(JsonObject block)
        {
            PromoteAndStripAliases(block, "SubmittedTotal", new[] { "submittedTotal" });
            PromoteAndStripAliases(block, "CorrectTotal", new[] { "correctTotal" });
            PromoteAndStripAliases(block, "CorrectPct", new[] { "correctPct" });
            PromoteAndStripAliases(block, "FastestElapsedSec", new[] { "fastestElapsedSec" });
            PromoteAndStripAliases(block, "FastestNickname", new[] { "fastestNickname" });
            PromoteAndStripAliases(block, "FastestTeamName", new[] { "fastestTeamName" });
            PromoteAndStripAliases(block, "ReactHeart", new[] { "reactHeart" });
            PromoteAndStripAliases(block, "ReactLaugh", new[] { "reactLaugh" });
            PromoteAndStripAliases(block, "ReactFire", new[] { "reactFire" });
            PromoteAndStripAliases(block, "ReactSad", new[] { "reactSad" });
            PromoteAndStripAliases(block, "ReactPoop", new[] { "reactPoop" });
            PromoteAndStripAliases(block, "Fastest", new[] { "fastest" });
            PromoteAndStripAliases(block, "Reactions", new[] { "reactions" });

            if (block["Fastest"] is JsonObject nestedFastest)
            {
                CanonicalizeFastestObject(nestedFastest);
            }

            if (block["Reactions"] is JsonObject nestedReactions)
            {
                PromoteAndStripAliases(nestedReactions, "Heart", new[] { "heart" });
                PromoteAndStripAliases(nestedReactions, "Laugh", new[] { "laugh" });
                PromoteAndStripAliases(nestedReactions, "Fire", new[] { "fire" });
                PromoteAndStripAliases(nestedReactions, "Sad", new[] { "sad" });
                PromoteAndStripAliases(nestedReactions, "Poop", new[] { "poop" });
            }
        }

        private static void CanonicalizeFastestObject(JsonObject fastest)
        {
            PromoteAndStripAliases(fastest, "EventUserID", new[] { "EventUserId", "eventUserId" });
            PromoteAndStripAliases(fastest, "ElapsedSec", new[] { "elapsedSec" });
            PromoteAndStripAliases(fastest, "ElapsedMs", new[] { "elapsedMs" });
            PromoteAndStripAliases(fastest, "Nickname", new[] { "nickname" });
            PromoteAndStripAliases(fastest, "TeamName", new[] { "teamName" });
        }

        private static JsonNode? GetFirstNonNull(JsonObject obj, params string[] keys)
        {
            foreach (var key in keys)
            {
                if (obj.TryGetPropertyValue(key, out var val) && val != null)
                {
                    return val;
                }
            }
            return null;
        }
    }
}
