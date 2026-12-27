# Composer popovers

Inline completion popovers directly above the composer for slash commands (`/`) and bot mentions (`@`).

| | |
|---|---|
| Parent | [Composer](../composer.md) |
| Subpages | None |
| Code | `FleetCore`: `SlashCommand`, `BotMention`; `PrimeFleet`: `QuietInstrumentComposer` |

## 1. Purpose and boundaries

- Owns: slash-command popover triggers, entries, filtering, second-level `/model` and `/thinking` pickers, skill insertion, offline notes, and bot-mention popover triggers, candidates, filtering, insertion, and IME/Esc handling.
- Does not own: `Cmd+K` shortcut that inserts `/` on an empty draft, or global Esc precedence → [Keyboard](../keyboard.md).
- Does not own: daemon `get_commands` query, model/thinking switch execution, and context-window warning dialog → [Session controls](../../system/session-controls.md), [Status line](../status-line.md).

## 2. Model

```
+--------------------------------------------+
| > /model        Switch session model       |  Up to ~7 rows,
|   /thinking     Set thinking level         |  active row scrolled
|   /skill:foo    ...                        |  into view
+--------------------------------------------+
| /mod|                                      |  Composer input
+--------------------------------------------+
```

### Slash-command popover

- Opens directly above the input box when `/` is typed as the **first character** of the composer (a `/` mid-sentence or on a later line never opens it).
- Lists `/model`, `/thinking`, and the session's skills from daemon `get_commands` (shown as `/skill:<name>`; an unsupported or failed query simply omits skills; see [Session controls](../../system/session-controls.md)).
- Filters live while typing (case-insensitive substring), showing at most ~7 rows with the active row scrolled into view.
- `/model` and `/thinking` open a second-level picker of available models or selectable thinking levels, filtered the same way.

### Bot-mention popover

- Opens directly above the input box when `@` is typed at the start of the composer or right after whitespace (an `@` inside a word, such as an email address, never opens it).
- Lists active bots across all bot tabs (`B`, `L`, `C`) in [sidebar order](../sidebar.md#2-model) with their online status dots:
  - While chatting with a bot in any bot tab: lists the other active bots (never the bot itself).
  - In a non-bot session: lists all active bots.
  - Works on all four sidebar tabs (`B`, `S`, `L`, `C`).
- Filters live while typing after `@` (case-insensitive substring).

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Closed | No active trigger token at cursor | No popover | Leading `/` or boundary `@` typed (or `Cmd+K` on empty draft) |
| Slash level 1 | `/` at index 0 of composer | Filtered list of `/model`, `/thinking`, and `/skill:<name>` (up to ~7 rows) | Item accepted, `/model` or `/thinking` enters level 2, `Esc`, or trigger deleted |
| Slash level 2 (`/model` or `/thinking`) | `/model` or `/thinking` accepted while row is online | Filtered picker of available models or selectable thinking levels | Choice accepted (executes switch and clears composer), `Esc`, or trigger deleted |
| Mention open | `@` at start of composer or after whitespace | Filtered list of active bots with online dots | Bot accepted (inserts `@<bot-name> `), `Esc`, or token deleted |
| Mention dismissed for token | `Esc` pressed while mention popover open | Popover hidden while composer stays focused | User types further on the token (re-opens) or moves away |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| `↑` / `↓` | Either popover open (no active IME marked text) | Moves active selection |
| `Tab` | Slash popover open | Completes the command name (popovers keep their own Tab behavior; see [Keyboard](../keyboard.md)) |
| `Tab` | Mention popover open | Accepts selected bot and inserts `@<bot-name> ` at cursor |
| `Enter` or mouse click | Slash popover open | Accepts selected row (a half-typed command is never sent while the popover is open): enters level 2 for `/model` / `/thinking`, runs immediate switch and clears composer on level-2 choice (using the same action and context-window warning as [Status line](../status-line.md)), or inserts `/skill:<name> ` for a skill so the user types and sends normally |
| `Enter` or mouse click | Mention popover open | Inserts `@<bot-name> ` at cursor (no double space when a space already follows), including mid-sentence |
| `Esc` | Slash popover open | Closes popover keeping the typed text ([Keyboard](../keyboard.md)) |
| `Esc` | Mention popover open | Dismisses popover for the current token without unfocusing the composer; typing on re-opens it |

## 5. Edge cases and invariants

- **Offline slash commands**: while the row is offline, `/model` and `/thinking` remain listed with an offline note; accepting them shows a brief inline error instead of failing silently.
- **Read-only thinking models**: `/thinking` offers the same selectable levels as the status line and cannot set a level on a read-only model ([Status line](../status-line.md)).
- **IME safety**: none of the popover keys (`↑`, `↓`, `Tab`, `Enter`, `Esc`) are intercepted while an input method has active marked text.
- **Plain-text mentions**: `@<bot-name>` is plain text with no special wire protocol or routing. See [Markdown and media](../conversation/markdown-and-media.md) for how mentions render in replies.
- **Live caret**: the mention popover and its Return/Tab acceptance follow the live caret. A programmatic draft update re-parses with the caret it placed, and acceptance happens only while the caret is inside (or at the end of) the active token — never from a stale caret elsewhere in the draft.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Composer](../composer.md) — host editor and submit behavior.
- [Status line](../status-line.md) — shared model/thinking switch menus and context-window warning.
- [Keyboard](../keyboard.md) — `Cmd+K`, Tab cycle exclusion, and Esc precedence.
- [Session controls](../../system/session-controls.md) — daemon `get_commands`, `set_model`, and `set_thinking_level`.
