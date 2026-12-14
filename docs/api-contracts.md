# OlimPub API & SignalR Contracts

## SQL Migration Path (Do Not Auto-Deploy)

1. `SQL\Migrations\002_Op_QuestionRecap_Reaction.sql` (if not already applied)
2. `SQL\Migrations\009_Op_QuestionStats.sql` — adds parallel statistics columns (`SubmittedTotal`, `CorrectTotal`, `ReactHeart`, `ReactLaugh`, `ReactFire`, `ReactSad`, `ReactPoop`, `FastestElapsedSec`, `FastestNickname`, `FastestTeamName`) to both `[OP].[tblQuestion]` (ALL-TIME) and `[OP].[tblEventQuestion]` (EVENT/NOW, plus `SyncFlg BIT NOT NULL DEFAULT 0`), and creates `[OP].[tblQuestionReactionLog]`.
3. `SQL\Procedures\OP.spChangeGame.sql` — deploys updated `[OP].[spChangeGame]`.
4. `SQL\Procedures\OP.spGetEventData.sql` — deploys updated `[OP].[spGetEventData]` (adds `OpLive` interlude columns).
5. `SQL\Migrations\010_Op_SeedAllTimeStats.sql` (revert: `SQL\Migrations\010_Op_SeedAllTimeStats_restore.sql`) — optional idempotent **data-seed migration** (no REST / SignalR contract change): backs up `[OP].[tblQuestion]` ALL-TIME stats (`qt.Code <> 'no_options'` only) into `[OP].[tblQuestionStatsSeedBackup]` and seeds deterministic ~30-quiz ALL-TIME aggregates.

---

## REST Endpoint

### `POST /api/op/game/change`
- **Auth:** Bearer JWT (`Authorization: Bearer <token>`)
- **Stored Procedure:** `[OP].[spChangeGame]`
- **Handler:** `OlimpubGameEndpoints.ChangeGame` (`OlimpubGameEndpoints.cs`) + `OlimpubDisplayPayloadNormalizer` (`OlimpubDisplayPayloadNormalizer.cs`)

#### Request Envelope
```json
{
  "EventID": 123,
  "Action": "Op.ShowInterlude",
  "Payload": {}
}
```

#### Response Envelope (HTTP 200)
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "Sikeres művelet"
}
```
> When `Op.ShowInterlude` is called for an excluded `no_options` question (`tblQuestionType.Code = 'no_options'`, in either a `main_quiz` or extra-game round), it returns HTTP 200 `{ "ReturnValue": 1, "ReturnDescription": "Interlude kihagyva (opció nélküli kérdés)." }` (or `"Interlude kihagyva (opció nélküli vagy extra játék kérdés)."` on the normal branch) as a clean no-op without changing `Screen`, `DisplayCast`, or `StateVersion`, and without emitting a SignalR ping. Extra-game questions (`tblRoundType.Code != 'main_quiz'`) are supported.

#### Error Response Envelope (HTTP 400 / 401)
```json
{
  "ReturnValue": -1,
  "ReturnDescription": "Hibaüzenet"
}
```

---

## 1. `Op.ShowInterlude` (QM / Organizer only)

Displays the question recap interlude screen (`Screen: "interlude"`, `Face: "interlude"`) with **paired NOW vs ALL-TIME statistics** and the human-readable correct answer (`CorrectAnswerText` + `ShowCorrect`, inline in the interlude summary — not a separate reveal screen) for the TV 4-box layout:
1. **Correct %**: `Now.CorrectPct` (`Now.CorrectTotal` / `Now.SubmittedTotal`) vs `AllTime.CorrectPct` (`AllTime.CorrectTotal` / `AllTime.SubmittedTotal`)
2. **Fastest correct**: `Now.Fastest` (`ElapsedSec`, `ElapsedMs`, `Nickname`, `TeamName`) vs `AllTime.Fastest` (`ElapsedSec`, `ElapsedMs`, `Nickname`, `TeamName`)
3. **5 Emojis**: `Now.Reactions` (`Heart`, `Laugh`, `Fire`, `Sad`, `Poop`) vs `AllTime.Reactions` (`Heart`, `Laugh`, `Fire`, `Sad`, `Poop`) — every `Op.React` counts
4. **Next question type**: `NextTypeLabel` / `Next` (unchanged)

- **Scope / Exclusions:** Supports both normal quiz (`tblRoundType.Code = 'main_quiz'`) and extra-game (`tblRoundType.Code != 'main_quiz'`, e.g. Párbaj EG1/`duel_speed`, Mozaik EG2, Karaoke EG3) `OP.tblEventQuestion` rows (requested via `Payload.Kind = "extra"` / `Payload.ExtraQuestionID`, or by passing an extra question's `EventQuestionID`). Still excludes `no_options` (`tblQuestionType.Code = 'no_options'`) in both normal and extra rounds (clean HTTP 200 no-op).
- **NOW & ALL-TIME Calculation:** Reads persisted ALL-TIME aggregates from `OP.tblQuestion` (`QuestionID`) and EVENT/NOW aggregates from `OP.tblEventQuestion` (`EventQuestionID`). On the extra-game path, if `OP.tblEventQuestion` NOW counters are `0` (or fastest is missing), NOW stats are computed live from latest active `OP.tblAnswer` rows and `OP.tblQuestionReactionLog` (falling back to `OP.tblQuestionReaction` / `OP.tblEventQuestionRecap` if present). When `tblEventQuestion.SyncFlg = 0` (round not yet closed), `AllTime` combines `tblQuestion + tblEventQuestion` in-flight (with `MIN` fastest logic) without mutating `tblQuestion`. When `SyncFlg = 1` (after `Op.CloseRound`), `AllTime` reads `tblQuestion` directly without double-counting. On the extra-game path, `FastestRecordBroken` (`BIT` / `boolean`) is `true` when `Now.FastestElapsedSec` is non-null and (`tblQuestion.FastestElapsedSec` is `NULL` or `Now.FastestElapsedSec < tblQuestion.FastestElapsedSec`), compared against `OP.tblQuestion.FastestElapsedSec` for both `SyncFlg = 0` and `SyncFlg = 1`.
- **Permissions:** QuizMaster (`RoleID = 7` or `RoleTypeID = 2`) or Organizer (`RoleTypeID = 1`)
- **State Persistence:**
  - `OP.tblEventSettings`: `Screen = 'interlude'`, `ScreenJson = @InterludeJson`, `StateVersion = StateVersion + 1`, `UpdatedAtUtc = @Now`
  - `OP.DisplayCast`: upsert `Face = 'interlude'`, `PayloadJson = @InterludeJson`, `StateVersion = @NextStateVersion`, `UpdatedAtUtc = @Now`
  - `OP.tblEventQuestionRecap`: refreshes `ReactionSummaryJson` from the 5 canonical NOW reaction totals
- **Action Filter / Normalizer:** Included in `OlimpubDisplayPayloadNormalizer.CanonicalDisplayActions` (`Op.ShowInterlude`); `OlimpubDisplayPayloadNormalizer` passes through and canonicalizes `Kind`, `ExtraQuestionID` (at root and in `Next`), `FastestRecordBroken`, `CorrectAnswerText`, `ShowCorrect`, `Now`, `AllTime`, nested `Fastest`, nested `Reactions`, `Next`, `RoundID`, and `EventQuestionID`. `Op.CastDisplay` also allows `Face = 'interlude'`.

### REST Request (`POST /api/op/game/change`)

#### Normal Quiz (`main_quiz`)
```json
{
  "EventID": 123,
  "Action": "Op.ShowInterlude",
  "Payload": {
    "EventQuestionID": 456
  }
}
```
> If `Payload.EventQuestionID` is omitted (aliases `EventQuestionId`, `QuestionID`, `QuestionId` also accepted), falls back to the latest `stopped` active `OP.tblEventQuestion` for the event (unchanged normal behavior).

#### Extra Game (`Payload.Kind = "extra"` — Párbaj EG1 / `duel_speed`, Mozaik EG2, Karaoke EG3)
```json
{
  "EventID": 123,
  "Action": "Op.ShowInterlude",
  "Payload": {
    "Kind": "extra",
    "ExtraQuestionID": 789
  }
}
```
> - `Payload.Kind`: `"extra"` (optional when `ExtraQuestionID` / `ExtraQuestionId` is supplied or when the supplied `EventQuestionID` belongs to a non-`main_quiz` round; typical to pass `"extra"` explicitly).
> - `Payload.ExtraQuestionID`: maps to `OP.tblEventQuestion.id` (aliases: `ExtraQuestionId`, `EventQuestionID`, `EventQuestionId`, `QuestionID`, `QuestionId`).
> - If no ID is provided with `Payload.Kind = "extra"`, falls back to the most recently stopped active extra question for the event (`eq.ActiveFlg = 1 AND eq.StatusCode = 'stopped' AND tblRoundType.Code != 'main_quiz'`, `ORDER BY eq.StoppedAtUtc DESC, eq.id DESC`).
> - `Op.StopExtraQuestion` does **not** switch to `"interlude"`; interlude is triggered explicitly via `Op.ShowInterlude`.

### Face `"interlude"` Schema (`ScreenJson` / `DisplayCast.Payload` / SignalR `Payload`)
Also returned in `GET /api/op/event/{id}` under `OpLive.ScreenPayload` (when `OpLive.Screen === "interlude"`) and `DisplayCast.Payload` (when `DisplayCast.Face === "interlude"`).

```json
{
  "Screen": "interlude",
  "Face": "interlude",
  "EventQuestionID": 456,
  "QuestionID": 88,
  "RoundID": 12,
  "SortIndex": 3,
  "QuestionNo": 3,
  "RoundQuestionCount": 10,
  "TopicName": "Történelem",
  "TypeCode": "single",
  "TypeLabel": "Egyválasztós",
  "CorrectAnswerText": "Budapest",
  "ShowCorrect": true,
  "AnsweredCount": 24,
  "CorrectCount": 18,
  "CorrectPct": 75.00,
  "RosterCount": 28,
  "FastestEventUserID": 901,
  "FastestNickname": "Peti",
  "FastestTeamName": "Kék Oroszlán",
  "FastestElapsedMs": 2340,
  "FastestElapsedSec": 2.340,
  "Fastest": {
    "EventUserID": 901,
    "Nickname": "Peti",
    "TeamName": "Kék Oroszlán",
    "ElapsedMs": 2340,
    "ElapsedSec": 2.340
  },
  "Now": {
    "SubmittedTotal": 24,
    "CorrectTotal": 18,
    "CorrectPct": 75.00,
    "FastestElapsedSec": 2.340,
    "FastestNickname": "Peti",
    "FastestTeamName": "Kék Oroszlán",
    "Fastest": {
      "ElapsedSec": 2.340,
      "ElapsedMs": 2340,
      "Nickname": "Peti",
      "TeamName": "Kék Oroszlán"
    },
    "Reactions": {
      "Heart": 5,
      "Laugh": 3,
      "Fire": 7,
      "Sad": 1,
      "Poop": 0
    },
    "ReactHeart": 5,
    "ReactLaugh": 3,
    "ReactFire": 7,
    "ReactSad": 1,
    "ReactPoop": 0
  },
  "AllTime": {
    "SubmittedTotal": 120,
    "CorrectTotal": 84,
    "CorrectPct": 70.00,
    "FastestElapsedSec": 1.850,
    "FastestNickname": "Anna",
    "FastestTeamName": "Piros Rókák",
    "Fastest": {
      "ElapsedSec": 1.850,
      "ElapsedMs": 1850,
      "Nickname": "Anna",
      "TeamName": "Piros Rókák"
    },
    "Reactions": {
      "Heart": 22,
      "Laugh": 14,
      "Fire": 31,
      "Sad": 4,
      "Poop": 2
    },
    "ReactHeart": 22,
    "ReactLaugh": 14,
    "ReactFire": 31,
    "ReactSad": 4,
    "ReactPoop": 2
  },
  "GlobalAnsweredTotal": 72,
  "GlobalCorrectTotal": 51,
  "GlobalCorrectPct": 70.83,
  "Global": {
    "AnsweredTotal": 72,
    "CorrectTotal": 51,
    "CorrectPct": 70.83
  },
  "NextEventQuestionID": 457,
  "NextTypeCode": "order",
  "NextTypeLabel": "Sorrendező",
  "Next": {
    "EventQuestionID": 457,
    "No": 4,
    "Total": 10,
    "TypeCode": "order",
    "TypeLabel": "Sorrendező"
  },
  "Reactions": [
    { "Glyph": "🔥", "Count": 7 },
    { "Glyph": "❤️", "Count": 5 },
    { "Glyph": "😂", "Count": 3 },
    { "Glyph": "😢", "Count": 1 }
  ],
  "TopReaction": {
    "Glyph": "🔥",
    "Count": 7
  },
  "ComputedAtUtc": "2026-12-12T10:15:30.1230000+00:00",
  "StateVersion": 42
}
```

#### Extra-Game Face `"interlude"` Schema (`Kind: "extra"`)
Uses the exact same interlude schema as normal quiz, plus root `Kind`, `ExtraQuestionID`, `FastestRecordBroken`, and `Next.ExtraQuestionID`:

```json
{
  "Screen": "interlude",
  "Face": "interlude",
  "Kind": "extra",
  "ExtraQuestionID": 789,
  "EventQuestionID": 789,
  "QuestionID": 205,
  "RoundID": 19,
  "SortIndex": 2,
  "QuestionNo": 2,
  "RoundQuestionCount": 5,
  "TopicName": "Párbaj",
  "TypeCode": "single",
  "TypeLabel": "Egyválasztós",
  "CorrectAnswerText": "Budapest",
  "ShowCorrect": true,
  "AnsweredCount": 16,
  "CorrectCount": 12,
  "CorrectPct": 75.00,
  "RosterCount": 28,
  "FastestEventUserID": 901,
  "FastestNickname": "Peti",
  "FastestTeamName": "Kék Oroszlán",
  "FastestElapsedMs": 1420,
  "FastestElapsedSec": 1.420,
  "FastestRecordBroken": true,
  "Fastest": {
    "EventUserID": 901,
    "Nickname": "Peti",
    "TeamName": "Kék Oroszlán",
    "ElapsedMs": 1420,
    "ElapsedSec": 1.420
  },
  "Now": {
    "SubmittedTotal": 16,
    "CorrectTotal": 12,
    "CorrectPct": 75.00,
    "FastestElapsedSec": 1.420,
    "FastestNickname": "Peti",
    "FastestTeamName": "Kék Oroszlán",
    "Fastest": {
      "ElapsedSec": 1.420,
      "ElapsedMs": 1420,
      "Nickname": "Peti",
      "TeamName": "Kék Oroszlán"
    },
    "Reactions": {
      "Heart": 4,
      "Laugh": 2,
      "Fire": 6,
      "Sad": 0,
      "Poop": 0
    },
    "ReactHeart": 4,
    "ReactLaugh": 2,
    "ReactFire": 6,
    "ReactSad": 0,
    "ReactPoop": 0
  },
  "AllTime": {
    "SubmittedTotal": 96,
    "CorrectTotal": 68,
    "CorrectPct": 70.83,
    "FastestElapsedSec": 1.420,
    "FastestNickname": "Peti",
    "FastestTeamName": "Kék Oroszlán",
    "Fastest": {
      "ElapsedSec": 1.420,
      "ElapsedMs": 1420,
      "Nickname": "Peti",
      "TeamName": "Kék Oroszlán"
    },
    "Reactions": {
      "Heart": 19,
      "Laugh": 11,
      "Fire": 29,
      "Sad": 3,
      "Poop": 1
    },
    "ReactHeart": 19,
    "ReactLaugh": 11,
    "ReactFire": 29,
    "ReactSad": 3,
    "ReactPoop": 1
  },
  "GlobalAnsweredTotal": 88,
  "GlobalCorrectTotal": 63,
  "GlobalCorrectPct": 71.59,
  "Global": {
    "AnsweredTotal": 88,
    "CorrectTotal": 63,
    "CorrectPct": 71.59
  },
  "NextEventQuestionID": 790,
  "NextTypeCode": "single",
  "NextTypeLabel": "Egyválasztós",
  "Next": {
    "EventQuestionID": 790,
    "ExtraQuestionID": 790,
    "No": 3,
    "Total": 5,
    "TypeCode": "single",
    "TypeLabel": "Egyválasztós"
  },
  "Reactions": [
    { "Glyph": "🔥", "Count": 6 },
    { "Glyph": "❤️", "Count": 4 },
    { "Glyph": "😂", "Count": 2 }
  ],
  "TopReaction": {
    "Glyph": "🔥",
    "Count": 6
  },
  "ComputedAtUtc": "2026-12-12T10:18:45.1230000+00:00",
  "StateVersion": 48
}
```

#### Field Reference (`Face: "interlude"`)
| Field | Type | Notes |
|---|---|---|
| `Screen`, `Face` | `string` | Always `"interlude"`. |
| `Kind` | `"extra"` *(extra path only)* | Present on extra-game interlude payloads (`"extra"`). Omitted on normal `main_quiz` payloads. |
| `ExtraQuestionID` | `number` *(extra path only)* | Equals `EventQuestionID` (`OP.tblEventQuestion.id`) on extra-game interlude payloads. |
| `EventQuestionID`, `QuestionID`, `RoundID` | `number` | Identifiers for the event question, base `OP.tblQuestion`, and `OP.tblRound`. |
| `SortIndex`, `QuestionNo`, `RoundQuestionCount` | `number` | `QuestionNo = SortIndex`; `RoundQuestionCount` = count of active `OP.tblEventQuestion` rows in the round. |
| `TopicName` | `string` | Topic name on `main_quiz`; round type / extra-game title (`tblRoundType.Name`, fallback topic name) on extra-game interludes. |
| `TypeCode`, `TypeLabel` | `string` | Lowercase `tblQuestionType.Code` and display `tblQuestionType.Name`. |
| `CorrectAnswerText`, `ShowCorrect` | `string \| null`, `boolean` | Formatted solution text from `OP.tblQuestionCorrectAnswer` / `OP.tblQuestionOption`; `ShowCorrect` is `true` iff non-empty. |
| `AnsweredCount`, `CorrectCount`, `CorrectPct`, `RosterCount` | `number` | Flat NOW totals + event roster count. |
| `FastestEventUserID`, `FastestNickname`, `FastestTeamName`, `FastestElapsedMs`, `FastestElapsedSec`, `Fastest` | `number \| string \| object \| null` | Fastest correct player in the current event (`null` if no correct answer). |
| `FastestRecordBroken` | `boolean` *(extra path only)* | `BIT` — `true` iff `Now.FastestElapsedSec` is non-null and (`OP.tblQuestion.FastestElapsedSec` is `null` or `Now.FastestElapsedSec < OP.tblQuestion.FastestElapsedSec`), evaluated against `OP.tblQuestion` for both `SyncFlg = 0` and `SyncFlg = 1`. |
| `Now`, `AllTime` | `object` | Paired NOW vs ALL-TIME stats (`SubmittedTotal`, `CorrectTotal`, `CorrectPct`, `FastestElapsedSec`, `FastestNickname`, `FastestTeamName`, `Fastest`, `Reactions`, `ReactHeart..ReactPoop`). |
| `GlobalAnsweredTotal`, `GlobalCorrectTotal`, `GlobalCorrectPct`, `Global` | `number`, `object` | Cumulative event-wide recap stats across stopped non-`no_options` questions. |
| `NextEventQuestionID`, `NextTypeCode`, `NextTypeLabel`, `Next` | `number \| string \| object \| null` | Next `pending`/`active` question in the same round (`null` if none). On extra-game interludes, `Next` includes both `EventQuestionID` and `ExtraQuestionID`. |
| `Reactions`, `TopReaction` | `array`, `object \| null` | Canonical NOW emoji counts (`Count > 0`, sorted `Count DESC`) and top reaction (`null` when empty). |
| `ComputedAtUtc`, `StateVersion` | `string`, `number` | ISO-8601 UTC timestamp and incremented `StateVersion`. |

#### Nullable Field Notes
- `CorrectAnswerText`: `string | null` — human-readable solution formatted per question type:
  - `single` / `multi`: comma-separated correct option values ordered by `SortIndex ASC` (e.g. `"Budapest"`, `"Párizs, Berlin, Róma"`)
  - `order`: arrow-separated sequence ordered by correct `SortIndex ASC` (e.g. `"1848 → 1914 → 1956"`)
  - `match`: semicolon-separated left-to-right pairs ordered by left `SortIndex ASC` (e.g. `"Magyarország → Budapest; Franciaország → Párizs"`)
  - `category`: semicolon-separated category groups ordered by earliest left `SortIndex ASC` (e.g. `"Gyümölcs: Alma, Banán; Zöldség: Répa"`)
  - `freetext`: primary display text before `|` delimiter (from `TextValue`, fallback `Option.Value`), comma-separated if multiple rows
  - `null` if no non-empty correct answer is configured for the question.
- `ShowCorrect`: `boolean` (`BIT`) — `true` (`1`) when `CorrectAnswerText` is available (non-null/non-empty), `false` (`0`) otherwise.
- `FastestEventUserID`, `FastestNickname`, `FastestTeamName`, `FastestElapsedMs`, `FastestElapsedSec`, `Fastest`, `Now.FastestElapsedSec`, `Now.FastestNickname`, `Now.FastestTeamName`, `Now.Fastest`: `null` when nobody answered correctly in this event (`CorrectFlg = 1 AND Ratio >= 1.0`).
- `AllTime.FastestElapsedSec`, `AllTime.FastestNickname`, `AllTime.FastestTeamName`, `AllTime.Fastest`: `null` when nobody has ever answered correctly.
- `NextEventQuestionID`, `NextTypeCode`, `NextTypeLabel`, `Next`: `null` when no remaining `pending`/`active` question exists in the round.
- `Now.Reactions` / `AllTime.Reactions`: always an object with all 5 integer counters (`Heart`, `Laugh`, `Fire`, `Sad`, `Poop`), mirrored as flat `ReactHeart`, `ReactLaugh`, `ReactFire`, `ReactSad`, `ReactPoop`.
- `Reactions`: always a JSON array (`[]` when all 5 NOW counters are 0), built from the 5 canonical emojis (`❤️`, `😂`, `🔥`, `😢`, `💩`) with `Count > 0`, sorted by `Count DESC`, canonical order `ASC`.
- `TopReaction`: first element of `Reactions`, or `null` when `Reactions` is empty.

### SignalR Broadcast (`EventName: "Op.ShowInterlude"`)
- **Target Groups (unchanged, 4 groups):** `event_{EventID}_gamer`, `event_{EventID}_gamemaster`, `event_{EventID}_organizer`, `event_{EventID}_display`
- **Shape:** Fat ping (same pattern as `Op.CastDisplay` — all interlude fields at root level plus `Action`, `EventID`, and nested `Payload` containing the Face `"interlude"` object). For extra-game interludes, the fat ping carries the extra-game Face `"interlude"` fields (`Kind: "extra"`, `ExtraQuestionID`, `FastestRecordBroken`, `Next.ExtraQuestionID`) both at root level and inside `Payload`:

```json
{
  "Screen": "interlude",
  "Face": "interlude",
  "EventQuestionID": 456,
  "QuestionID": 88,
  "RoundID": 12,
  "SortIndex": 3,
  "QuestionNo": 3,
  "RoundQuestionCount": 10,
  "TopicName": "Történelem",
  "TypeCode": "single",
  "TypeLabel": "Egyválasztós",
  "CorrectAnswerText": "Budapest",
  "ShowCorrect": true,
  "AnsweredCount": 24,
  "CorrectCount": 18,
  "CorrectPct": 75.00,
  "RosterCount": 28,
  "FastestEventUserID": 901,
  "FastestNickname": "Peti",
  "FastestTeamName": "Kék Oroszlán",
  "FastestElapsedMs": 2340,
  "FastestElapsedSec": 2.340,
  "Fastest": {
    "EventUserID": 901,
    "Nickname": "Peti",
    "TeamName": "Kék Oroszlán",
    "ElapsedMs": 2340,
    "ElapsedSec": 2.340
  },
  "Now": {
    "SubmittedTotal": 24,
    "CorrectTotal": 18,
    "CorrectPct": 75.00,
    "FastestElapsedSec": 2.340,
    "FastestNickname": "Peti",
    "FastestTeamName": "Kék Oroszlán",
    "Fastest": {
      "ElapsedSec": 2.340,
      "ElapsedMs": 2340,
      "Nickname": "Peti",
      "TeamName": "Kék Oroszlán"
    },
    "Reactions": {
      "Heart": 5,
      "Laugh": 3,
      "Fire": 7,
      "Sad": 1,
      "Poop": 0
    },
    "ReactHeart": 5,
    "ReactLaugh": 3,
    "ReactFire": 7,
    "ReactSad": 1,
    "ReactPoop": 0
  },
  "AllTime": {
    "SubmittedTotal": 120,
    "CorrectTotal": 84,
    "CorrectPct": 70.00,
    "FastestElapsedSec": 1.850,
    "FastestNickname": "Anna",
    "FastestTeamName": "Piros Rókák",
    "Fastest": {
      "ElapsedSec": 1.850,
      "ElapsedMs": 1850,
      "Nickname": "Anna",
      "TeamName": "Piros Rókák"
    },
    "Reactions": {
      "Heart": 22,
      "Laugh": 14,
      "Fire": 31,
      "Sad": 4,
      "Poop": 2
    },
    "ReactHeart": 22,
    "ReactLaugh": 14,
    "ReactFire": 31,
    "ReactSad": 4,
    "ReactPoop": 2
  },
  "GlobalAnsweredTotal": 72,
  "GlobalCorrectTotal": 51,
  "GlobalCorrectPct": 70.83,
  "Global": {
    "AnsweredTotal": 72,
    "CorrectTotal": 51,
    "CorrectPct": 70.83
  },
  "NextEventQuestionID": 457,
  "NextTypeCode": "order",
  "NextTypeLabel": "Sorrendező",
  "Next": {
    "EventQuestionID": 457,
    "No": 4,
    "Total": 10,
    "TypeCode": "order",
    "TypeLabel": "Sorrendező"
  },
  "Reactions": [
    { "Glyph": "🔥", "Count": 7 },
    { "Glyph": "❤️", "Count": 5 },
    { "Glyph": "😂", "Count": 3 },
    { "Glyph": "😢", "Count": 1 }
  ],
  "TopReaction": {
    "Glyph": "🔥",
    "Count": 7
  },
  "ComputedAtUtc": "2026-12-12T10:15:30.1230000+00:00",
  "StateVersion": 42,
  "Action": "Op.ShowInterlude",
  "EventID": 123,
  "Payload": {
    "Screen": "interlude",
    "Face": "interlude",
    "EventQuestionID": 456,
    "QuestionID": 88,
    "RoundID": 12,
    "SortIndex": 3,
    "QuestionNo": 3,
    "RoundQuestionCount": 10,
    "TopicName": "Történelem",
    "TypeCode": "single",
    "TypeLabel": "Egyválasztós",
    "CorrectAnswerText": "Budapest",
    "ShowCorrect": true,
    "AnsweredCount": 24,
    "CorrectCount": 18,
    "CorrectPct": 75.00,
    "RosterCount": 28,
    "FastestEventUserID": 901,
    "FastestNickname": "Peti",
    "FastestTeamName": "Kék Oroszlán",
    "FastestElapsedMs": 2340,
    "FastestElapsedSec": 2.340,
    "Fastest": {
      "EventUserID": 901,
      "Nickname": "Peti",
      "TeamName": "Kék Oroszlán",
      "ElapsedMs": 2340,
      "ElapsedSec": 2.340
    },
    "Now": {
      "SubmittedTotal": 24,
      "CorrectTotal": 18,
      "CorrectPct": 75.00,
      "FastestElapsedSec": 2.340,
      "FastestNickname": "Peti",
      "FastestTeamName": "Kék Oroszlán",
      "Fastest": {
        "ElapsedSec": 2.340,
        "ElapsedMs": 2340,
        "Nickname": "Peti",
        "TeamName": "Kék Oroszlán"
      },
      "Reactions": {
        "Heart": 5,
        "Laugh": 3,
        "Fire": 7,
        "Sad": 1,
        "Poop": 0
      },
      "ReactHeart": 5,
      "ReactLaugh": 3,
      "ReactFire": 7,
      "ReactSad": 1,
      "ReactPoop": 0
    },
    "AllTime": {
      "SubmittedTotal": 120,
      "CorrectTotal": 84,
      "CorrectPct": 70.00,
      "FastestElapsedSec": 1.850,
      "FastestNickname": "Anna",
      "FastestTeamName": "Piros Rókák",
      "Fastest": {
        "ElapsedSec": 1.850,
        "ElapsedMs": 1850,
        "Nickname": "Anna",
        "TeamName": "Piros Rókák"
      },
      "Reactions": {
        "Heart": 22,
        "Laugh": 14,
        "Fire": 31,
        "Sad": 4,
        "Poop": 2
      },
      "ReactHeart": 22,
      "ReactLaugh": 14,
      "ReactFire": 31,
      "ReactSad": 4,
      "ReactPoop": 2
    },
    "GlobalAnsweredTotal": 72,
    "GlobalCorrectTotal": 51,
    "GlobalCorrectPct": 70.83,
    "Global": {
      "AnsweredTotal": 72,
      "CorrectTotal": 51,
      "CorrectPct": 70.83
    },
    "NextEventQuestionID": 457,
    "NextTypeCode": "order",
    "NextTypeLabel": "Sorrendező",
    "Next": {
      "EventQuestionID": 457,
      "No": 4,
      "Total": 10,
      "TypeCode": "order",
      "TypeLabel": "Sorrendező"
    },
    "Reactions": [
      { "Glyph": "🔥", "Count": 7 },
      { "Glyph": "❤️", "Count": 5 },
      { "Glyph": "😂", "Count": 3 },
      { "Glyph": "😢", "Count": 1 }
    ],
    "TopReaction": {
      "Glyph": "🔥",
      "Count": 7
    },
    "ComputedAtUtc": "2026-12-12T10:15:30.1230000+00:00",
    "StateVersion": 42
  }
}
```

---

## 1b. `GET /api/op/event/{id}` — `OpLive` Interlude Columns (`OP.spGetEventData`)

When `OP.tblEventSettings.Screen = 'interlude'`, the single-row `OpLive` dataset parses the interlude question ID directly from `es.ScreenJson` (even if the active round's focused `eq` row differs or is null) and returns the authenticated player's own answer status for that interlude question:

| Column | SQL Type | JSON Type | Behavior |
|---|---|---|---|
| `InterludeEventQuestionID` | `INT NULL` | `number \| null` | Parsed from `JSON_VALUE(es.ScreenJson, '$.EventQuestionID')` (fallbacks: `$.EventQuestionId`, `$.Payload.EventQuestionID`) when `es.Screen = 'interlude'`; `null` otherwise. |
| `MyAnswerSubmitted` | `BIT` | `boolean` | `true` when `es.Screen = 'interlude'`, `@MyEventUserID` is resolved, and an active `OP.tblAnswer` row exists for `(EventQuestionID = InterludeEventQuestionID, EventUserID = @MyEventUserID, ActiveFlg = 1)` belonging to `@EventID`; `false` otherwise. |
| `MyAnswerCorrect` | `BIT NULL` | `boolean \| null` | `true` when `MyAnswerSubmitted = true` and `CorrectFlg = 1` (with `Ratio IS NULL OR Ratio >= 1.0000`); `false` when `MyAnswerSubmitted = true` and wrong/partial; `null` when not submitted, not on interlude, or `@MyEventUserID` is null (e.g. display token). |
| `MyAnswerRatio` | `DECIMAL(5,4) NULL` | `number \| null` | Player's `OP.tblAnswer.Ratio` (`0.0000`..`1.0000`) when `MyAnswerSubmitted = true`; `null` otherwise. |

### Example `OpLive` Fragment (Authenticated Player on Interlude Screen)
```json
{
  "OpLive": {
    "StateVersion": 42,
    "Screen": "interlude",
    "DisplayState": "interlude",
    "EventQuestionID": 457,
    "InterludeEventQuestionID": 456,
    "MyAnswerSubmitted": true,
    "MyAnswerCorrect": true,
    "MyAnswerRatio": 1.0000,
    "ScreenPayload": {
      "Screen": "interlude",
      "Face": "interlude",
      "EventQuestionID": 456,
      "CorrectAnswerText": "Budapest",
      "ShowCorrect": true
    }
  }
}
```
> When `OpLive.Screen !== "interlude"`, `InterludeEventQuestionID`, `MyAnswerCorrect`, and `MyAnswerRatio` are `null`, and `MyAnswerSubmitted` is `false`. On interlude when the player did not submit an answer (or on display token auth where `@MyEventUserID` is `NULL`), `MyAnswerSubmitted` is `false` and `MyAnswerCorrect` / `MyAnswerRatio` are `null`.

---

## 2. Statistics Lifecycle (`OP.spChangeGame`)

1. **`Op.SubmitAnswer`** (normal `main_quiz`, non-`no_options`):
   - **HTTP Response Body:** Returns HTTP 200 `{ "ReturnValue": 1 }` only — **never** exposes `Correct` or `Ratio` in the HTTP response body (nor in the SignalR broadcast).
   - Updates `OP.tblEventQuestion`: increments `SubmittedTotal`, increments `CorrectTotal` when `CorrectFlg = 1 AND Ratio >= 1.0`, and updates `FastestElapsedSec` (`ElapsedMs / 1000.0`), `FastestNickname`, and `FastestTeamName` when faster than current `FastestElapsedSec` (or null). If a player re-submits on the same question, recomputes active latest-answer stats so counts and fastest stay exact.
2. **`Op.React`** (normal `main_quiz`, non-`no_options`):
   - Preserves the unique `(EventQuestionID, EventUserID)` UPSERT on `OP.tblQuestionReaction`.
   - Logs every reaction tap into `OP.tblQuestionReactionLog` and increments the corresponding `OP.tblEventQuestion` counter (`ReactHeart`, `ReactLaugh`, `ReactFire`, `ReactSad`, `ReactPoop`) on every `Op.React`. Accepts both canonical keys (`heart`, `laugh`, `fire`, `sad`, `poop`) and Unicode glyphs (`❤️`/`❤`, `😂`/`🤣`, `🔥`, `😢`/`😭`, `💩`) via binary-collation safe matching.
3. **`Op.StopQuestion` / `Op.StopExtraQuestion`**:
   - Does **NOT** switch `Screen` / `DisplayCast.Face` to `"interlude"` and does **NOT** emit an `Op.ShowInterlude` SignalR event (unchanged for both normal and extra questions).
   - For normal `main_quiz` non-`no_options` questions, reconciles `OP.tblEventQuestion` (`SubmittedTotal`, `CorrectTotal`, `FastestElapsedSec`, `FastestNickname`, `FastestTeamName`, and `React*` from `OP.tblQuestionReactionLog` when present) so EVENT/NOW stats are guaranteed current.
   - Merges recap snapshot into `OP.tblEventQuestionRecap` (`AnsweredCount`, `CorrectCount`, `RosterCount`, `Fastest*`, `Global*`, `Next*`, `ReactionSummaryJson`, `ComputedAtUtc`, `StateVersion`).
4. **`Op.ShowInterlude`**:
   - Supports both normal `main_quiz` and extra-game (`tblRoundType.Code != 'main_quiz'`) questions; skips `no_options` only (returns HTTP 200 no-op).
   - Emits paired `Now` vs `AllTime` payload (`Screen: "interlude"`, `Face: "interlude"`), and on the extra-game path adds `Kind: "extra"`, `ExtraQuestionID`, `FastestRecordBroken`, and `Next.ExtraQuestionID` (with live `OP.tblAnswer` / `OP.tblQuestionReactionLog` fallback when `OP.tblEventQuestion` NOW stats are 0).
5. **`Op.CloseRound`**:
   - Merges unsynced (`SyncFlg = 0`) normal `main_quiz` non-`no_options` `OP.tblEventQuestion` rows in the round into `OP.tblQuestion` (`SubmittedTotal`, `CorrectTotal`, `ReactHeart/Laugh/Fire/Sad/Poop` additive; `FastestElapsedSec`/`FastestNickname`/`FastestTeamName` updated with `MIN` logic where new `FastestElapsedSec < existing`), then sets `SyncFlg = 1` on merged `OP.tblEventQuestion` rows.
6. **`Op.ResetRound`**:
   - Zeroes `OP.tblEventQuestion` stats (`SubmittedTotal..ReactPoop = 0`, `Fastest* = NULL`, `SyncFlg = 0`) and deletes `tblEventQuestionRecap`, `tblQuestionReaction`, `tblQuestionReactionLog` for the round. Does **not** touch `OP.tblQuestion`.
7. **`Op.ReopenQuestion`**:
   - Clears that `OP.tblEventQuestion` row's stats (`SubmittedTotal..ReactPoop = 0`, `Fastest* = NULL`, `SyncFlg = 0`) and deletes its `tblEventQuestionRecap`, `tblQuestionReaction`, `tblQuestionReactionLog` rows. Does **not** touch `OP.tblQuestion`.

---

## 3. `Op.StopQuestion` / `Op.StopExtraQuestion`

### REST Request (`POST /api/op/game/change`)
```json
{
  "EventID": 123,
  "Action": "Op.StopQuestion",
  "Payload": {
    "EventQuestionID": 456
  }
}
```

### SignalR Broadcast (`EventName: "Op.StopQuestion"` or `"Op.StopExtraQuestion"`)
- **Target Groups:** `event_{EventID}_gamer`, `event_{EventID}_gamemaster`, `event_{EventID}_organizer`, `event_{EventID}_display`
- **Unchanged payload** (screen stays `"question"`, no interlude ping emitted):

```json
{
  "Action": "Op.StopQuestion",
  "EventID": 123,
  "EventQuestionID": 456,
  "ActiveEventQuestionID": 456,
  "RoundID": 12,
  "Screen": "question",
  "QuestionStatus": "stopped",
  "StoppedAtUtc": "2026-12-12T10:15:30.1230000+00:00",
  "ClockPaused": false,
  "ClockLeftMs": 0,
  "StateVersion": 41,
  "Payload": {
    "EventQuestionID": 456,
    "ActiveEventQuestionID": 456,
    "RoundID": 12,
    "Screen": "question",
    "QuestionStatus": "stopped",
    "StoppedAtUtc": "2026-12-12T10:15:30.1230000+00:00",
    "ClockPaused": false,
    "ClockLeftMs": 0,
    "StateVersion": 41
  }
}
```

---

## 4. `Op.React` (Player / Any Event Member — Persisted + Counted + Fanout)

- **Permissions:** Allowed for players, QM, and organizers (in non-privileged whitelist in `OP.spChangeGame`).
- **Persistence:**
  - Upserts into `OP.tblQuestionReaction` with unique key `(EventQuestionID, EventUserID)` (`UQ_OP_tblQuestionReaction_Question_User`), preserving one-player-one-glyph UX.
  - For normal `main_quiz` non-`no_options` questions, appends every reaction to `OP.tblQuestionReactionLog` and increments `OP.tblEventQuestion.ReactHeart` / `ReactLaugh` / `ReactFire` / `ReactSad` / `ReactPoop` so **every `Op.React` counts**.
  - `EventQuestionID` is read from `Payload.EventQuestionID` (aliases `EventQuestionId`, `QuestionID`, `QuestionId`, `ExtraQuestionID`, `ExtraQuestionId`); if omitted, falls back to the active round's `FocusedEventQuestionID` or the latest `active`/`stopped` question in the event.
- **StateVersion:** Does **not** increment `OP.tblEventSettings.StateVersion` (returns `@CurrentStateVersion`).

### REST Request (`POST /api/op/game/change`)
```json
{
  "EventID": 123,
  "Action": "Op.React",
  "Payload": {
    "EventQuestionID": 456,
    "Glyph": "fire"
  }
}
```
> `EventQuestionID` is optional. `Glyph` accepts both canonical keys (`heart`, `laugh`, `fire`, `sad`, `poop`) and Unicode emojis (`❤️`, `😂`, `🔥`, `😢`, `💩`).

### SignalR Broadcast (`EventName: "Op.React"`)
- **Target Groups:** `event_{EventID}_gamemaster`, `event_{EventID}_organizer`, `event_{EventID}_display` (preserved fanout)

```json
{
  "Action": "Op.React",
  "EventID": 123,
  "EventQuestionID": 456,
  "Glyph": "fire",
  "StateVersion": 41,
  "Payload": {
    "EventQuestionID": 456,
    "Glyph": "fire",
    "StateVersion": 41
  }
}
```

---

# Afterparty (AP) API & SignalR Contracts — Step 1 (MP3 Catalog Blob Primary Playback)

## SQL Migration Path (Dual-Env: `eventjoy-apptest` + `eventjoy-test`)

1. `SQL\Tables\AP.CatalogTracks.sql` — adds `MediaBlobUrl NVARCHAR(512) NULL` (idempotent `COL_LENGTH` guard).
2. `SQL\Procedures\AP.spSearchCatalog.sql` — returns `MediaBlobUrl` (`NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N'')`).
3. `SQL\Procedures\AP.spGetEventTrackPool.sql` — returns `MediaBlobUrl` (`NULLIF(LTRIM(RTRIM(ct.MediaBlobUrl)), N'')`).
4. `SQL\Procedures\AP.spChangeAfterparty.sql` — primary `Local` playback from `MediaBlobUrl` in `Ap.AddPoolToSetlist` & `Ap.AddCatalogToSetlist`, and `/ap-media/catalog/` allowlist in blob URL hardening (`Ap.CreateTrack`, `Ap.AddTrackToSetlist`, `Ap.AcceptWish`).
5. Idempotent combined mirror script: `C:\Users\user\Projects\eventjoy-test\scripts\ap-afterparty-catalog-mediabloburl.sql` (included in `apply-ap-sql-dual-env.ps1`).

### Playback Source Priority (Catalog / Pool -> Setlist & Playback Hint)

1. **`Local` (PRIMARY):** If `AP.CatalogTracks.MediaBlobUrl` is present (non-empty), `SourceType = "Local"`, `LocalFilePath = MediaBlobUrl`. YouTube Data API v3 lookup is **skipped**.
2. **`YouTube` (FALLBACK):** Otherwise, if `Payload.YouTubeVideoId` (add-to-setlist), cached `AP.CatalogTracks.YouTubeVideoId`, or live `AfterpartyYouTubeResolver` (`ApYouTubeApiKey` / `YouTubeApiKey`) yields a video ID -> `SourceType = "YouTube"`, `YouTubeVideoId = <id>` (and writes back to `AP.CatalogTracks.YouTubeVideoId` when `NULL`).
3. **`Text` (FINAL FALLBACK):** Otherwise -> `SourceType = "Text"`, `LocalFilePath = null`, `YouTubeVideoId = null`.

### Blob URL Hardening (`AP.spChangeAfterparty`)

For `SourceType = "Local"` with non-null `LocalFilePath` in `Ap.CreateTrack`, `Ap.AddTrackToSetlist` (inline track), and `Ap.AcceptWish`:
- Under `@AllowedBlobBaseUrl` (derived from `ApMediaBlobHost` or `AzureWebJobsStorage`, normalized to `<base>/ap-media`):
  - Allowed: `<base>/ap-media/{EventID}/{singleFileName}` **and** `<base>/ap-media/catalog/{singleFileName}`
- Fallback when `@AllowedBlobBaseUrl` is `NULL`:
  - Allowed: `https://<account>.blob.core.windows.net/ap-media/{EventID}/{singleFileName}` **and** `https://<account>.blob.core.windows.net/ap-media/catalog/{singleFileName}`
- Rejected (`400 Bad Request`, `ReturnValue: -1`, `"Csak feltöltött EventJoy hangfájl engedélyezett"`): query strings (`?`), fragments (`#`), `..`, `\`, whitespace, nested subfolders, foreign hosts, or other events' folders.

---

## REST Endpoints

### 1. `GET /api/ap/catalog` (DJ) & `GET /api/sysadmin/ap/catalog` (Sysadmin)
- **Stored Procedure:** `[AP].[spSearchCatalog]`
- **Handlers:** `AfterpartyEndpoints.SearchAfterpartyCatalog`, `SysadminAfterpartyCatalogEndpoints.SearchCatalog`
- **Response (`200 OK` — `GET /api/ap/catalog?eventId=40`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "Total": 2,
    "Items": [
      {
        "Id": 2,
        "Artist": "Queen",
        "Title": "Don't Stop Me Now",
        "IsHungarian": false,
        "EraCode": "Seventies",
        "EraLabelHu": "70-es évek",
        "GenreCode": "Rock",
        "GenreLabelHu": "Rock",
        "PopularityScore": 96,
        "SourceFileName": "Queen - Don't Stop Me Now.mp3",
        "MediaBlobUrl": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/2.mp3",
        "InEventPool": false
      }
    ]
  }
}
```
> `GET /api/sysadmin/ap/catalog` returns the same `Total` and `Items[]` schema inside `"Data"` (without `Result1`/`Result2`). `InEventPool` is omitted when `eventId` is not supplied. `MediaBlobUrl` is `string | null`.

### 2. `GET /api/ap/event/{eventId}/pool` (DJ)
- **Stored Procedure:** `[AP].[spGetEventTrackPool]`
- **Handler:** `AfterpartyEndpoints.GetAfterpartyEventTrackPool`
- **Response (`200 OK`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "EventId": 40,
    "SessionId": 1,
    "Items": [
      {
        "PoolId": 101,
        "CatalogTrackId": 1,
        "Artist": "Neoton Família",
        "Title": "Santa Maria",
        "IsHungarian": true,
        "EraCode": "Eighties",
        "EraLabelHu": "80-as évek",
        "GenreCode": "Pop",
        "GenreLabelHu": "Pop",
        "PopularityScore": 88,
        "SourceFileName": "Neoton Família - Santa Maria.mp3",
        "MediaBlobUrl": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/1.mp3",
        "SortOrder": 1,
        "Notes": "Nyitó blokk",
        "CreatedAt": "2026-12-11T19:30:00+00:00",
        "InSetlist": false
      }
    ]
  }
}
```

### 3. `GET /api/ap/catalog/{catalogTrackId}/playback-hint` (DJ / Sysadmin)
- **Handler:** `AfterpartyEndpoints.GetAfterpartyCatalogPlaybackHint`
- **Behavior:** Prefers `Local` from `AP.CatalogTracks.MediaBlobUrl` (no YouTube API call). Falls back to cached `AP.CatalogTracks.YouTubeVideoId`, then live YouTube Data API v3 (`search.list`, writing back to cache), then `Text`.
- **Response (`200 OK`, primary `Local` MP3 catalog blob):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "CatalogTrackId": 1,
    "SourceType": "Local",
    "LocalFilePath": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/1.mp3",
    "MediaBlobUrl": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/1.mp3",
    "YouTubeVideoId": null,
    "FromCache": true
  }
}
```
- **Response (`200 OK`, fallback `YouTube`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "CatalogTrackId": 1,
    "SourceType": "YouTube",
    "LocalFilePath": null,
    "MediaBlobUrl": null,
    "YouTubeVideoId": "dQw4w9WgXcQ",
    "FromCache": true
  }
}
```
- **Response (`200 OK`, fallback `Text`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "CatalogTrackId": 1,
    "SourceType": "Text",
    "LocalFilePath": null,
    "MediaBlobUrl": null,
    "YouTubeVideoId": null,
    "FromCache": false
  }
}
```

### 4. `POST /api/ap/session/change` — `Ap.AddPoolToSetlist` & `Ap.AddCatalogToSetlist`
- **Stored Procedure:** `[AP].[spChangeAfterparty]`
- **Handler:** `AfterpartyEndpoints.ChangeAfterpartySession` (skips YouTube Data API v3 lookup whenever `AP.CatalogTracks.MediaBlobUrl` is present)
- **Request (`Ap.AddPoolToSetlist`):**
```json
{
  "EventID": 40,
  "Action": "Ap.AddPoolToSetlist",
  "Payload": {
    "PoolItemId": 101,
    "SortOrder": 3,
    "Locked": false
  }
}
```
- **Response (`Ap.AddPoolToSetlist`, `200 OK` — primary `Local` MP3 blob):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "Pool szám hozzáadva a setlisthez.",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "Pool szám hozzáadva a setlisthez." }],
  "Result2": {
    "SessionId": 1,
    "StateVersion": 19,
    "SetlistItemId": 15,
    "TrackId": 22,
    "CatalogTrackId": 1,
    "PoolItemId": 101,
    "SortOrder": 3,
    "SourceType": "Local",
    "LocalFilePath": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/1.mp3",
    "MediaBlobUrl": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/1.mp3",
    "YouTubeVideoId": null
  }
}
```
- **Request (`Ap.AddCatalogToSetlist`):**
```json
{
  "EventID": 40,
  "Action": "Ap.AddCatalogToSetlist",
  "Payload": {
    "CatalogTrackId": 2,
    "SortOrder": 4,
    "Locked": false
  }
}
```
- **Response (`Ap.AddCatalogToSetlist`, `200 OK` — primary `Local` MP3 blob):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "Katalógusszám hozzáadva a setlisthez.",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "Katalógusszám hozzáadva a setlisthez." }],
  "Result2": {
    "SessionId": 1,
    "StateVersion": 20,
    "SetlistItemId": 16,
    "TrackId": 23,
    "CatalogTrackId": 2,
    "SortOrder": 4,
    "SourceType": "Local",
    "LocalFilePath": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/2.mp3",
    "MediaBlobUrl": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/2.mp3",
    "YouTubeVideoId": null
  }
}
```

---

## SignalR Broadcast (`EventName: "Ap.Setlist"`)

- **Target Groups:** `event_{EventID}_gamemaster`, `event_{EventID}_participant`, `event_{EventID}_display`
- **Privacy Filter (`AfterpartyEndpoints.StripLocalFilePathForNonDj`):** `LocalFilePath` is populated **only** for `event_{EventID}_gamemaster` (DJ). For `_participant` and `_display`, `LocalFilePath` is stripped to `null`.
- **Payload (`event_{EventID}_gamemaster` on `Ap.AddPoolToSetlist` / `Ap.AddCatalogToSetlist` with primary `Local` catalog MP3 blob):**
```json
{
  "Action": "Ap.AddPoolToSetlist",
  "EventID": 40,
  "SessionId": 1,
  "StateVersion": 19,
  "ChangedSetlistItemId": 15,
  "NowPlaying": null,
  "Setlist": [
    {
      "Id": 15,
      "SessionId": 1,
      "TrackId": 22,
      "SortOrder": 3,
      "Status": "Queued",
      "LikeCount": 0,
      "DislikeCount": 0,
      "Locked": false,
      "AcceptedFromWishId": null,
      "StartedAt": null,
      "PlayedAt": null,
      "CreatedAt": "2026-12-11T21:10:00+00:00",
      "Title": "Santa Maria",
      "Artist": "Neoton Família",
      "Bpm": null,
      "Genre": "Pop",
      "Era": "80-as évek",
      "EnergyScore": null,
      "SourceType": "Local",
      "LocalFilePath": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/catalog/1.mp3",
      "SpotifyTrackId": null,
      "YouTubeVideoId": null,
      "DurationSeconds": null,
      "WishVoteCount": null
    }
  ],
  "RecentlyPlayed": []
}
```
> For `_participant` and `_display`, the same payload is broadcast with `"LocalFilePath": null` on `NowPlaying`, `Setlist[]`, and `RecentlyPlayed[]`.

---

## Dual-Environment Deploy Notes (Step 2 Prep)

| Environment | Function App | Resource Group | Region | API URL | SQL DB | Storage Account | CI Branch |
|---|---|---|---|---|---|---|---|
| Test | `eventjoy-apptest-api` | `eventjoy-apptest_group` | West Europe | `https://apitest.eventjoy.hu/api` | `eventjoy-apptest` | `eventjoyappteststorage` | `test` |
| Prod | `eventjoy-test-api` | `eventjoy-test-api_group` | Canada Central | `https://api.eventjoy.hu/api` | `eventjoy-test` | `eventjoyteststorage` | `main` |

Deploy skeleton: `scripts\publish-api-dual-env.ps1` (`-Target Both|Test|Prod`, `-DryRun`). Always apply `apply-ap-sql-dual-env.ps1` to both DBs before publishing API binaries.

---

## Afterparty Spotify (DJ mixer)

- **Class:** `AfterpartySpotifyEndpoints` (`AfterpartySpotifyEndpoints.cs`)
- **SQL / Persistence:** Nincs SQL tábla- vagy eljárás-módosítás; a Spotify tokenek nem kerülnek SQL-be mentésre.
- **SignalR:** Nincs SignalR broadcast (a két végpont kizárólag a DJ kliens Spotify OAuth PKCE beléptetését és a Web Playback SDK konfigurációját szolgálja ki).
- **Auth szabály (mindkét végpontra):**
  - Kötelező érvényes Bearer JWT (`401 Unauthorized`, ha hiányzik vagy lejárt).
  - Pozitív `eventId` (`> 0`) kötelező (`400 Bad Request`, ha hiányzik vagy érvénytelen).
  - Eszköz-token (`EventId` claim / `TokenEventId`) esetén kizárólag a saját eseményhez engedélyezett (`403 Forbidden`, ha más `eventId`).
  - `Sysadmin` jogosultsággal átengedve; egyébként `IsUserDjAsync(conn, userId, eventId)` ellenőrzés (`EJ.tblEventUser` / `EJ.tblEventRole` / `EJ.tblRole`: `RoleTypeID IN (1, 2)`, `RoleID = 7`, vagy `Code IN ('organizer','host','owner','game_master','gamemaster','quizmaster','qm','staff','contributor','dj')`), különben `403 Forbidden`.

### 1. `GET /api/ap/spotify/config?eventId={eventId}` (DJ / Sysadmin)
- **Handler:** `AfterpartySpotifyEndpoints.GetAfterpartySpotifyConfig`
- **Query paraméterek:**
  - `eventId` (kötelező, `long > 0`; alias: `eventID`)
- **Response (`200 OK`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "ClientId": "<ApSpotifyClientId>",
    "RedirectUri": "https://apptest.eventjoy.hu/spotify-callback",
    "Scopes": [
      "streaming",
      "user-read-email",
      "user-read-private",
      "user-read-playback-state",
      "user-modify-playback-state"
    ]
  }
}
```
> `RedirectUri` opcionális (`string | null`). Az `ApSpotifyClientSecret` **soha** nem kerül visszaadásra.

- **Hibakódok (`GET /api/ap/spotify/config`):**
  - `400 Bad Request`: hiányzó vagy érvénytelen `eventId` (`ReturnValue: -1`, `"Érvénytelen eventId paraméter."`).
  - `401 Unauthorized`: hiányzó, érvénytelen vagy lejárt JWT (`"Érvénytelen vagy lejárt bejelentkezési token!"`).
  - `403 Forbidden`: másik eseményhez tartozó eszköz-token (`"Ez az eszköz-token másik eseményhez tartozik."`) vagy hiányzó DJ/szervezői jogosultság (`"Nincs DJ vagy szervezői jogosultságod a Spotify lejátszás kezeléséhez."`).
  - `503 Service Unavailable`: `ApSpotifyClientId` nincs beállítva (`"Spotify nincs konfigurálva."`).

### 2. `POST /api/ap/spotify/token` (DJ / Sysadmin)
- **Handler:** `AfterpartySpotifyEndpoints.ExchangeAfterpartySpotifyToken`
- **Működés:** Szerveroldali Spotify OAuth 2.0 PKCE authorization code csere (`POST https://accounts.spotify.com/api/token`, `application/x-www-form-urlencoded`, `Authorization: Basic base64(ApSpotifyClientId:ApSpotifyClientSecret)`). A `ClientSecret`, `Code`, `CodeVerifier` és a kapott tokenek **soha** nem kerülnek naplózásra vagy SQL-be.
- **Query paraméter (opcionális, ha a törzsben meg van adva):** `eventId` (`long > 0`; ha query-ben és body-ban is szerepel, egyezniük kell).
- **Request Body (`application/json`):**
```json
{
  "EventId": 40,
  "Code": "<spotify-authorization-code>",
  "RedirectUri": "https://apptest.eventjoy.hu/spotify-callback",
  "CodeVerifier": "<pkce-code-verifier>"
}
```
> Validáció: `EventId` (`> 0`, query-ből vagy body-ból), `Code` (kötelező, max 2048 karakter), `RedirectUri` (kötelező, max 512 karakter), `CodeVerifier` (kötelező, max 2048 karakter).

- **Response (`200 OK`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "AccessToken": "<spotify-access-token>",
    "ExpiresIn": 3600,
    "RefreshToken": "<spotify-refresh-token-or-null>",
    "TokenType": "Bearer"
  }
}
```
> `RefreshToken` értéke `string | null`.

- **Hibakódok (`POST /api/ap/spotify/token`):**
  - `400 Bad Request`: üres/hibás JSON, hiányzó vagy érvénytelen `EventId` / `Code` / `RedirectUri` / `CodeVerifier`, hosszkorlát túllépése (`RedirectUri > 512`, `Code > 2048`, `CodeVerifier > 2048`), vagy a Spotify API 400/401 hibát ad (`"Spotify token csere sikertelen."`, opcionálisan a Spotify `error`/`error_description` részletével).
  - `401 Unauthorized`: hiányzó, érvénytelen vagy lejárt JWT (`"Érvénytelen vagy lejárt bejelentkezési token!"`).
  - `403 Forbidden`: másik eseményhez tartozó eszköz-token vagy hiányzó DJ/szervezői jogosultság az adott `EventId`-hez.
  - `503 Service Unavailable`: `ApSpotifyClientId` vagy `ApSpotifyClientSecret` nincs beállítva (`"Spotify nincs konfigurálva."`), vagy a Spotify token endpoint átmenetileg nem elérhető / időtúllépés történt.

### Function App settings (`AfterpartySpotifyEndpoints`)

| Setting név | Kötelező | Láthatóság / Megjegyzés |
|---|---|---|
| `ApSpotifyClientId` | Kötelező | Publikus — a `GET /api/ap/spotify/config` visszaadja a DJ kliensnek, és a szerveroldali token cseréhez is szükséges. |
| `ApSpotifyClientSecret` | Kötelező | **SECRET (csak szerveroldalon)** — kizárólag a `POST /api/ap/spotify/token` Basic Auth fejlécében használva; soha nem adható ki kliensnek és nem logolható. |
| `ApSpotifyRedirectUri` | Opcionális | Alapértelmezett OAuth Redirect URI a kliens számára (`null`, ha nincs beállítva). |

- **Környezetenkénti beállítás (teszt és éles külön-külön kapja az App Settings értékeket):**
  - **Teszt (`eventjoy-apptest-api` / `apitest.eventjoy.hu`):** `ApSpotifyClientId`, `ApSpotifyClientSecret`, `ApSpotifyRedirectUri = https://apptest.eventjoy.hu/spotify-callback`
  - **Éles (`eventjoy-test-api` / `api.eventjoy.hu`):** `ApSpotifyClientId`, `ApSpotifyClientSecret`, `ApSpotifyRedirectUri = https://app.eventjoy.hu/spotify-callback`
- **Spotify Developer Dashboard ("Redirect URIs"):**
  - Fel kell venni: `https://apptest.eventjoy.hu/spotify-callback` (teszt / apptest) és `https://app.eventjoy.hu/spotify-callback` (éles).
  - Capacitor natív kliens esetén a custom URL scheme (pl. `hu.eventjoy.app://spotify-callback`) külön regisztrálandó a Spotify Developer Dashboard Redirect URIs listájában.
- **Local dev:** a `local.settings.json` `Values` blokkjában adható meg `ApSpotifyClientId`, `ApSpotifyClientSecret`, `ApSpotifyRedirectUri` (titkot ne commitolj a repóba).

---

## Afterparty YouTube Search & Import-to-Setlist (DJ)

- **Classes:** `AfterpartyYouTubeEndpoints` (`AfterpartyYouTubeEndpoints.cs`), `AfterpartyYouTubeResolver` (`AfterpartyYouTubeResolver.cs`)
- **SQL / Persistence:** Nincs új SQL tábla, eljárás vagy migráció — a `POST /api/ap/youtube/import-setlist` kizárólag C#-ból vezérli a meglévő `[AP].[spChangeAfterparty]` akciókat (`Ap.CreateTrack` + `Ap.AddTrackToSetlist`, illetve `WishId` megadása esetén `Ap.AcceptWish`).
- **SignalR:**
  - `GET /api/ap/youtube/search`: nincs SignalR broadcast.
  - `POST /api/ap/youtube/import-setlist`: a `[AP].[spChangeAfterparty]` outbox-ot publikálja Service Bus-on keresztül (`Ap.Setlist`, valamint `WishId` esetén `Ap.Wish` is). Nem-DJ (`_participant`, `_display`) csoportoknál a `LocalFilePath` mező a `StripLocalFilePathForNonDj` szűrővel `null`-ra törlődik.
- **Auth szabály:**
  - Kötelező érvényes Bearer JWT (`401 Unauthorized`, ha hiányzik vagy lejárt).
  - Pozitív `eventId` (`> 0`) kötelező (`400 Bad Request`, ha hiányzik vagy érvénytelen).
  - Eszköz-token (`EventId` claim / `TokenEventId`) esetén kizárólag a saját eseményhez engedélyezett (`403 Forbidden`, ha más `eventId`).
  - DJ jogosultság ellenőrzése `EJ.tblEventUser` / `EJ.tblEventRole` / `EJ.tblRole` alapján (`RoleTypeID IN (1, 2)`, `RoleID = 7`, vagy `Code IN ('organizer','host','owner','game_master','gamemaster','quizmaster','qm','staff','contributor','dj')`). A keresésnél (`GET`) Sysadmin bypass engedélyezett; az importnál (`POST`) az `[AP].[spChangeAfterparty]` szabályainak megfelelően esemény-szintű DJ tagság kötelező.

### 1. `GET /api/ap/youtube/search?eventId={eventId}&q={query}` (DJ / Sysadmin)
- **Handler:** `AfterpartyYouTubeEndpoints.SearchAfterpartyYouTube`
- **Működés:** YouTube Data API v3 `search.list` (`part=snippet&type=video`) + batched `videos.list` (`part=contentDetails`) a pontos hossz (`DurationSeconds`, `Duration`) lekéréséhez. Ha a `videos.list` hívás sikertelen, a találati lista `DurationSeconds: null`, `Duration: null` értékekkel akkor is visszaadásra kerül.
- **Query paraméterek:**
  - `eventId` (kötelező, `long > 0`; alias: `eventID`)
  - `q` (kötelező, nem üres szöveg, max 200 karakter; alias: `query`)
  - `maxResults` (opcionális, `int > 0`, alapértelmezett: `10`, felső korlát: `20`)
- **Response (`200 OK`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "EventId": 40,
    "Query": "queen don't stop me now",
    "Items": [
      {
        "VideoId": "HgzGwKwLmgM",
        "Title": "Queen - Don't Stop Me Now (Official Video)",
        "ChannelTitle": "Queen Official",
        "DurationSeconds": 212,
        "Duration": "3:32",
        "ThumbnailUrl": "https://i.ytimg.com/vi/HgzGwKwLmgM/mqdefault.jpg"
      }
    ]
  }
}
```
> `DurationSeconds`, `Duration` és `ThumbnailUrl` mezők értéke `null` lehet (pl. élő stream vagy ha a `videos.list` hívás sikertelen).

- **Hibakódok (`GET /api/ap/youtube/search`):**
  - `400 Bad Request`: hiányzó/érvénytelen `eventId`, üres/túl hosszú `q`, vagy érvénytelen `maxResults`.
  - `401 Unauthorized`: hiányzó, érvénytelen vagy lejárt JWT.
  - `403 Forbidden`: másik eseményhez tartozó eszköz-token vagy hiányzó DJ/szervezői jogosultság.
  - `502 Bad Gateway`: váratlan YouTube Data API válasz.
  - `503 Service Unavailable`: `ApYouTubeApiKey` / `YouTubeApiKey` nincs beállítva (`"YouTube API nincs konfigurálva."`), YouTube kvóta/403/429 vagy átmeneti elérhetetlenség.

### 2. `POST /api/ap/youtube/import-setlist` (DJ)
- **Handler:** `AfterpartyYouTubeEndpoints.ImportAfterpartyYouTubeToSetlist`
- **Működés (szerveroldali lépések):**
  1. DJ jogosultság, nyitott Afterparty szesszió (`Draft`/`Active`/`Paused`) és opcionális `WishId` (`Pending` státusz) előellenőrzése SQL-ben, még a letöltés előtt.
  2. Ha `Title` vagy `Artist` hiányzik (vagy elérhető a YouTube API kulcs), `videos.list` (`part=snippet,contentDetails`) lekérés, majd `"Artist - Title"` heurisztikus bontás a `snippet.title` mezőből (a gyakori `(Official Video)` / `[Official Audio]` jelölések eltávolításával; elválasztó hiányában a `channelTitle` `" - Topic"` nélküli neve az előadó).
  3. Hang letöltése és MP3 konvertálása ideiglenes mappába `yt-dlp` (+ `ffmpeg`) alfolyamattal, szigorúan max **20 MB** (`AfterpartyMediaEndpoints.MaxAudioSizeBytes`). Az ideiglenes mappa `finally` blokkban mindig törlődik.
  4. Feltöltés Azure Blob Storage-ba: `ap-media/{EventId}/{guid}.mp3` (`Content-Type: audio/mpeg`, SAS-mentes publikus Blob URL). Ha a későbbi SQL művelet elhasal, a feltöltött blob best-effort törlésre kerül.
  5. `[AP].[spChangeAfterparty]` hívás: `Ap.CreateTrack` (`SourceType = "Local"`, `LocalFilePath = BlobUrl`, `YouTubeVideoId = VideoId`, opcionális `DurationSeconds`), majd:
     - `WishId` nélkül: `Ap.AddTrackToSetlist` (`TrackId`)
     - `WishId` megadásával: `Ap.AcceptWish` (`WishId`, `TrackId`), amely beállítja a `SetlistItems.AcceptedFromWishId` és `Wishes.Status = 'Accepted'` / `ResolvedSetlistItemId` kapcsolatokat is.
  6. SignalR outbox üzenetek kiküldése Service Bus-on (`Ap.Setlist`, `WishId` esetén `Ap.Wish` is).
- **Query paraméter (opcionális, ha a törzsben meg van adva):** `eventId` (`long > 0`; ha query-ben és body-ban is szerepel, egyezniük kell).
- **Request Body (`application/json`):**
```json
{
  "EventId": 40,
  "VideoId": "HgzGwKwLmgM",
  "WishId": 55,
  "Title": "Don't Stop Me Now",
  "Artist": "Queen"
}
```
> - `EventId`: kötelező (`long > 0`, body-ból vagy query-ből).
> - `VideoId`: kötelező — 11 karakteres YouTube azonosító (`^[A-Za-z0-9_-]{11}$`) vagy teljes YouTube URL (szerveroldalon normalizálva és validálva parancsinjekció ellen).
> - `WishId`: opcionális (`long > 0`). Ha meg van adva, a nyitott szesszió adott `Pending` kívánságát fogadja el az importált track-kel.
> - `Title`, `Artist`: opcionálisak (max 250 karakter). Ha bármelyik hiányzik, a szerver a YouTube `videos.list` metaadatából tölti ki.

- **Response (`200 OK`):**
```json
{
  "ReturnValue": 1,
  "ReturnDescription": "OK",
  "Result1": [{ "ReturnValue": 1, "ReturnDescription": "OK" }],
  "Result2": {
    "EventId": 40,
    "SessionId": 12,
    "StateVersion": 15,
    "TrackId": 123,
    "SetlistItemId": 456,
    "SortOrder": 5,
    "WishId": 55,
    "VideoId": "HgzGwKwLmgM",
    "Title": "Don't Stop Me Now",
    "Artist": "Queen",
    "DurationSeconds": 212,
    "SourceType": "Local",
    "BlobUrl": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/40/a1b2c3d4e5f67890a1b2c3d4e5f67890.mp3",
    "LocalFilePath": "https://eventjoyappteststorage.blob.core.windows.net/ap-media/40/a1b2c3d4e5f67890a1b2c3d4e5f67890.mp3",
    "FileSizeBytes": 4215808
  }
}
```
> `WishId` és `DurationSeconds` értéke `null` lehet, ha nem alkalmazható.

- **Hibakódok (`POST /api/ap/youtube/import-setlist`):**
  - `400 Bad Request`: hibás/üres JSON, érvénytelen `EventId`/`VideoId`/`WishId`, 250 karakternél hosszabb `Title`/`Artist`, nincs nyitott afterparty szesszió, nem `Pending` a megadott kívánság, vagy a letöltött/konvertált hangfájl meghaladja a 20 MB korlátot (`"A hangfájl túl nagy (max 20 MB)."`).
  - `401 Unauthorized`: hiányzó, érvénytelen vagy lejárt JWT.
  - `403 Forbidden`: másik eseményhez tartozó eszköz-token vagy hiányzó DJ/szervezői jogosultság.
  - `404 Not Found`: a megadott `WishId` vagy `VideoId` nem található.
  - `502 Bad Gateway`: `yt-dlp` letöltés vagy MP3 konvertálás sikertelen (pl. korlátozott/nem elérhető videó).
  - `503 Service Unavailable`: `yt-dlp` vagy `ffmpeg` bináris nem elérhető a szerveren, vagy `Title` nincs megadva és a YouTube API nincs konfigurálva.
  - `504 Gateway Timeout`: `yt-dlp` alfolyamat túllépte az `ApYtDlpTimeoutSeconds` időkorlátot.

### Function App settings & Azure Deploy Notes (`AfterpartyYouTubeEndpoints`)

| Setting név | Kötelező | Alapértelmezett / Megjegyzés |
|---|---|---|
| `ApYouTubeApiKey` | Kereséshez kötelező (fallback: `YouTubeApiKey`) | **SECRET** — YouTube Data API v3 kulcs. Soha nem logolható (a lekérdezési URL sem logolható). |
| `AzureWebJobsStorage` | Importnál kötelező | **SECRET** — `ap-media` Blob tároló kapcsolati lánc. |
| `ApMediaBlobHost` | Opcionális | Egyedi publikus host/CDN az `ap-media` konténerhez (ha nincs megadva, a storage account URL-je használt). |
| `ApYtDlpPath` | Opcionális | Teljes elérési út a `yt-dlp` / `yt-dlp.exe` binárishoz. Ha üres, a kód automatikusan keresi a `tools/` és a Function App gyökérkönyvtárában (Windows: `yt-dlp.exe`, Linux: `yt-dlp` / `yt-dlp_linux`), végül a rendszer `PATH`-ban. |
| `ApFfmpegLocation` | Opcionális | Elérési út az `ffmpeg` (+ `ffprobe`) binárishoz vagy mappájához. Ha üres, a kód keresi a `tools/` és a gyökérkönyvtárban, egyébként a `yt-dlp` a `PATH`-ból használja. |
| `ApYtDlpAudioQuality` | Opcionális | Alapértelmezett: `5` (VBR ~128–160 kbps MP3, hogy a legtöbb 3–10 perces szám bőven 20 MB alatt maradjon). Elfogadott: `0`–`9` vagy `64K`–`320K`. |
| `ApYtDlpTimeoutSeconds` | Opcionális | Alapértelmezett: `90` (tartomány: `15`–`240` mp) az egyedi `yt-dlp` alfolyamatra. |
| `ApYtDlpCookiesPath` | Opcionális | **SECRET fájl** — opcionális Netscape `cookies.txt` fájl elérési útja, ha Azure adatközponti IP-ről a YouTube bot-ellenőrzést dob. A fájl tartalma soha nem logolható. |

#### Local dev (Windows, `func start`)
- Afterparty YouTube import (`POST /api/ap/youtube/import-setlist`) lokálisan **`tools\yt-dlp.exe`**, **`tools\ffmpeg.exe`**, **`tools\ffprobe.exe`** fájlokat vár a Function App futási könyvtárában (nem a rendszer `PATH`-ban).
- Egyszer futtasd: `.\scripts\ensure-ap-yt-tools-windows.ps1`, majd `dotnet build` (a `EventJoy_Api.csproj` a `tools\win\` tartalmát a build kimenet `tools\` mappájába másolja). Ezután `func start` — titkok csak `local.settings.json`-ban, ne commitolj.

#### Deploy & Üzemeltetési megjegyzések (`yt-dlp` + `ffmpeg` Azure-on)
1. **Bináris függőségek (Windows és Linux kompatibilis):**
   - A `POST /api/ap/youtube/import-setlist` futtatásához **`yt-dlp`** és **`ffmpeg`** (és `ffprobe`) szükséges.
   - **Windows Function App:** csomagold a `yt-dlp.exe`, `ffmpeg.exe`, `ffprobe.exe` binárisokat a publish kimenet `tools\` almappájába (vagy add meg `ApYtDlpPath` / `ApFfmpegLocation` App Settingben, pl. `D:\home\site\wwwroot\tools\yt-dlp.exe`).
   - **Linux Function App / Custom Container:** telepítsd a container image-be (`apt-get install -y ffmpeg` + standalone `yt-dlp_linux` -> `/usr/local/bin/yt-dlp` futtatási joggal `chmod +x`), vagy csomagold a `tools/yt-dlp` + `tools/ffmpeg` fájlokat a csomagba.
2. **Function Timeout & HTTP korlátok:**
   - Egy hosszabb szám letöltése + MP3 konvertálása + blob feltöltése 15–90 másodpercig is tarthat.
   - `host.json`-ban szükség esetén növelhető a `"functionTimeout"` (Consumption plan: max `00:10:00`, alapértelmezett `00:05:00`; Premium/Dedicated: még magasabb). Figyelem: az Azure Functions HTTP trigger gateway-nél ~230 másodperces kemény HTTP válasz-timeout van, ezért az alapértelmezett `ApYtDlpTimeoutSeconds = 90` biztonságosan ez alatt marad.
3. **Biztonságos naplózás (titkok nélkül):**
   - Sem az `ApYouTubeApiKey`/`YouTubeApiKey` (és az azt tartalmazó YouTube API URL), sem a `JwtSecret`, sem az `AzureWebJobsStorage`, sem az `ApYtDlpCookiesPath` fájl tartalma nem kerül naplózásra.
   - A `VideoId` szigorú `^[A-Za-z0-9_-]{11}$` regex validáción esik át és `ProcessStartInfo.ArgumentList` + `--` opciózáróval kerül átadásra (shell injection kizárva).
4. **Fallback, ha a `yt-dlp` Azure-on blokkolva van vagy nem elérhető:**
   - A **`GET /api/ap/youtube/search`** végpont teljesen független a `yt-dlp`-től (csak YouTube Data API v3-at használ), így minden környezetben működik.
   - Ha a `yt-dlp` bináris nincs telepítve (`503`) vagy a YouTube blokkolja az Azure IP-tartományt (`502` — bot check):
     - Opció A: Azure-on konfigurálható `ApYtDlpCookiesPath` (vagy dedikált konténeres/VM-es worker proxy).
     - Opció B (azonnali fallback a kliensben): a DJ továbbra is hozzáadhatja a számot `SourceType = "YouTube"` (`YouTubeVideoId`) módban az `Ap.AddTrackToSetlist` akcióval (vagy feltölthet saját MP3-at a `GET /api/ap/tracks/upload-url` végponton keresztül).
