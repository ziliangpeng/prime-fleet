# Transcript

The chronological list of rendered conversation items, pending user bubbles, subagent spawn lines, gutter timestamps, and the live streaming indicator.

| | |
|---|---|
| Parent | [Conversation pane](../conversation.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentConversation`; `FleetCore`: `Conversation`, `TranscriptTimestamps` |

## 1. Purpose and boundaries

- Owns: visual item types in the main transcript (user bubbles, assistant text, collapsed start prompt, compaction divider, error line, spawn line, pending bubbles and tags), gutter timestamp formatting and tooltips, and the bottom `working` indicator.
- Does not own: collapsed activity trace groups and detail cards → [Activity trace](activity-trace.md).
- Does not own: Markdown elements, tables, SVG, and local images inside assistant text → [Markdown and media](markdown-and-media.md).
- Does not own: voice clip bubble anatomy and playback controls → [Voice](../voice.md).
- Does not own: snapshot/event projection and spawn-line event sources → [Conversation model](../../system/conversation-model.md).
- Does not own: pending send lifecycle and delivery modes → [Sending](../../system/sending.md).

## 2. Model

```
+---------+--------------------------------------------------+
|  14:02  |  ▸ session start prompt                          |
|  14:02  |                          [ User message bubble ] |
|  14:02  |  ▸ ran 3 tools                                   |
|  14:03  |  Assistant Markdown response (full width)        |
|  14:03  |  ⑂ worker-name · running · Open ›                |
|  14:04  |  ────────────── context compacted ────────────── |
|  14:05  |                   [ Pending bubble ]  [steer]    |
|         |  working                                         |
+---------+--------------------------------------------------+
  gutter    item body
```

| Item type | Rendering |
|---|---|
| Session start prompt | The first user message of a session (the bot's start prompt) collapses into `▸ session start prompt` |
| User message | Right-aligned bubble, plain text |
| Pending user message | Pending right-aligned bubble shown from send until it appears in the transcript, carrying a small `steer` or `follow-up` tag until the daemon delivers it |
| Voice clip bubble | Right-aligned playable clip bubble interleaved chronologically with its owning session's transcript ([Voice](../voice.md), [Voice system](../../system/voice.md)) |
| Activity trace | Collapsed `▸ ran N tools` group for non-text events between visible messages ([Activity trace](activity-trace.md)) |
| Assistant text | Left-aligned, full width, selectable rendered Markdown ([Markdown and media](markdown-and-media.md)) |
| Subagent spawn line | Clickable line `⑂ name · status · Open ›`, one per child within its parent conversation (`rlmChildId`), no live duration; status comes from [Subagents](../../system/subagents.md) |
| Compaction divider | Thin divider labeled `context compacted` |
| Turn error | Short red line with the error for failed or aborted assistant turns |
| Working indicator | `working` indicator at the bottom of the transcript while the session is busy |

### Gutter timestamps

- Narrow left gutter carrying a tiny `HH:MM` per main transcript item, aligned to the item's first line.
- A timestamp in the same minute as the previous row is dimmed further.
- A main item on a day other than the current day includes its date (`Dec 1, 14:02`, adding the year when it differs from the current year); the gutter label stays on one line in its fixed column.
- Expanded activity/tool rows show seconds-level time (`HH:MM:SS`) in their own gutter column, dimmed when the minute repeats the previous row's, without an inline date.
- Hovering any item or activity-row gutter label shows a tooltip with the exact date and time (weekday, date, and seconds).
- Typography and theme: ~10–11 pt in tertiary / quaternary label colors, adapting to light and dark mode; 12h/24h format follows the system setting. Items without a timestamp show nothing.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Idle | Attached session is not running a turn | Static transcript items | User sends or daemon streams a turn |
| Streaming | Daemon emits live turn events | New output streams live at the bottom (as in the terminal UI); `working` indicator shown at the bottom | Turn finishes, fails, or aborts |
| Preparing delivery | User starts a [guarded send](../../system/sending.md#sending-from-a-saved-transcript) | Pending bubble with the `Preparing…` caption and mode tag | Handoff changes it to Pending delivery; refusal removes it |
| Pending delivery | User submits a message | Pending bubble with `steer` or `follow-up` tag | Daemon delivers the message into the transcript (or send fails; see [Composer](../composer.md)) |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click `▸ session start prompt` | First user message collapsed | Expands / collapses the session start prompt |
| Click `Open ›` on a spawn line | Spawn line visible in parent transcript | Selects the child the line resolves to (see [Conversation model](../../system/conversation-model.md) "Subagent spawn line sources"), same action as clicking its tree row, opening [Subagent view](subagent-view.md); subagent panel visibility is unchanged |
| Hover gutter timestamp | Item or expanded activity row has a timestamp | Shows tooltip with weekday, date, and seconds |

## 5. Edge cases and invariants

- **One spawn line per child**: keyed by `rlmChildId`, with no live duration; status is read from the single subagent tree model ([Subagents](../../system/subagents.md)).
- **No side-question leakage**: side questions and answers never appear in the main transcript ([Side questions](../side-questions.md)).
- **Selectable assistant text**: all rendered assistant text remains selectable for copy and Quote Selection ([Composer](../composer.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Conversation pane](../conversation.md) — scroll follow, history window, and wake states.
- [Activity trace](activity-trace.md) — collapsed event groups and seconds-level row timestamps.
- [Markdown and media](markdown-and-media.md) — Markdown rendering inside assistant messages.
- [Subagent view](subagent-view.md) — destination when clicking `Open ›` on a spawn line.
- [Voice](../voice.md) — interleaved voice clip bubbles.
- [Conversation model](../../system/conversation-model.md) — snapshot/event projection and spawn-line sources.
- [Sending](../../system/sending.md) — pending bubble tracking and delivery.
