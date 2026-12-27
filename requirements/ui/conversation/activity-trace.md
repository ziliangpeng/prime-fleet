# Activity trace

Two-level disclosure UI for collapsing non-text activity (tool calls, tool results, subagent replies, heartbeats, inter-agent messages, and thinking) between visible messages.

| | |
|---|---|
| Parent | [Conversation pane](../conversation.md) |
| Subpages | None |
| Code | `FleetCore`: `ActivityTraceDisclosure`, `Conversation`; `PrimeFleet`: `QuietInstrumentConversation`, `QuietInstrumentChildView` |

## 1. Purpose and boundaries

- Owns: grouping of non-text items into `▸ ran N tools`, two independent disclosure levels, detail card rendering, in-memory disclosure lifetime, row anatomy (glyphs, timing, error indicators, chevron slot), summary timing split, and assistive-technology metadata.
- Does not own: Tab focus cycle order and Esc precedence across the window → [Keyboard](../keyboard.md).
- Does not own: seconds-level gutter timestamps on expanded activity rows → [Transcript](transcript.md).
- Does not own: palette color tokens for hover and keyboard focus → [Visual design](../visual-design.md).

## 2. Model

```
Level 0 (collapsed):
  ▸ ran N tools  (thinking 1.2s · tools 4.8s)

Level 1 (group open — compact single-line rows):
  ▾ ran N tools
    14:02:11  ✦ Thinking summary ...                  1.2s  [▸]
    14:02:12  ⌘ tool_name ...                         0.8s  [▾]
              +----------------------------------------------+
              | Selectable detail card (truncated to a sane  |  Level 2 (row open,
              | length, outside the row button)              |  outside row button)
              +----------------------------------------------+
    14:02:13  ⌘ empty_tool ...                        0.1s  [ ]  (non-interactive slot)
```

- **Group scope**: collapses everything between two visible messages that is not user or assistant text — tool calls, tool results, subagent replies, heartbeats, messages from other agents, and thinking — in both root transcripts and read-only child transcripts.
- **Level 1 (group header)**: full-width button (`▸ ran N tools`) that toggles only the compact single-line event list. The collapsed summary shows the full tool count and a numeric tool subtotal only if there is at least one tool row and every tool row has a duration. The thinking segment is separate.
- **Level 2 (row disclosure)**: each eligible row shows a single-line title, leading `⌘` (tool) or `✦` (thinking) glyph (other event glyphs unchanged), timing, error indicators, and a quiet trailing chevron in a fixed-width slot so durations stay aligned. Individual tool rows show known durations and leave unknown times blank. Thinking rows from loaded history stay untimed. See [Conversation model](../../system/conversation-model.md#timing-in-loaded-history) for loaded-history timing sources and [live tool execution timing](../../system/conversation-model.md#timing-in-live-tool-execution) for live timing sources.
- **Detail card**: rendered outside the row button so selecting text never toggles the row; detail text is truncated to a sane length.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Group collapsed | Default on first render, or user activates open group header | Single line `▸ ran N tools` with separate thinking and tool segments, timed as described above | User activates group header |
| Group open | User activates collapsed group header | Compact single-line rows; first open shows compact rows only (no auto-opening for errors or newly arrived rows, no bulk expand-all); reopening in the same session restores previously opened rows | User activates group header or switches sessions |
| Row open (running) | User opens a row while still streaming before detail arrives | Shows a running placeholder inside the detail card and updates in place while streaming | User closes row or switches sessions |
| Row open (finished) | User opens a finished row with non-empty detail | Shows truncated selectable detail card outside the row button; multiple rows may be open at once | User closes row or switches sessions |
| Row non-interactive | Finished row with empty detail | Fixed-width trailing chevron slot stays empty; row cannot be toggled | — |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click or `Space` / `Return` on group header | Group focused or clicked | Toggles only Level 1 (compact row list) |
| Click or `Space` / `Return` on eligible row | Row has detail or is running | Independently toggles that row's Level 2 detail card |
| Select text inside detail card | Detail card open | Selects text without toggling the parent row |
| `Tab` / `Shift+Tab` | Stepping through transcript | Enters, traverses group headers and open group's expandable rows, and exits cleanly without trapping Tab ([Keyboard](../keyboard.md)) |
| `Esc` | Trace control has keyboard focus | Leaves trace focus without altering composer, voice, subagent tree, or sidebar shortcuts ([Keyboard](../keyboard.md)) |

## 5. Edge cases and invariants

- **No auto-open or expand-all**: errors and newly arrived rows never auto-open; there is no bulk expand-all control.
- **Session-scoped in-memory state**: closing and reopening a group within the same session restores its opened rows; switching sessions clears disclosure state, and so does a transcript row-epoch change (a replacement that cannot prove its shared rows rebuilds row identity — the open rows die with their rows instead of moving to another row, #331); nothing persists to disk.
- **Alignment**: the fixed-width trailing chevron slot keeps row durations aligned across expandable and non-interactive rows.
- **Visual tokens**: hover and keyboard focus use the interface's existing palette tokens ([Visual design](../visual-design.md)).
- **Accessibility**: group and row buttons expose kind, title, duration, and expanded/collapsed state to assistive technology. VoiceOver follows the same timing rules as the visible labels: a partial tool subtotal is not announced, and unknown row times are omitted.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Transcript](transcript.md) — main transcript items and `HH:MM:SS` activity gutter timestamps.
- [Subagent view](subagent-view.md) — uses the same two-level activity trace in read-only child transcripts.
- [Keyboard](../keyboard.md) — Tab focus cycle and Esc precedence.
- [Visual design](../visual-design.md) — palette tokens for hover and focus.
