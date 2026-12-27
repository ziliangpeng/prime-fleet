# Side questions (BTW)

UI for asking ephemeral side questions against live session context without interrupting the main turn, shown either as an inline card above the composer or in the inspector's BTW tab.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | None |
| Code | `PrimeFleet`: `SideQuestionView`, `QuietInstrumentComposer`, `QuietInstrumentPanel`; `FleetCore`: `SideQuestion` |

## 1. Purpose and boundaries

- Owns: Side Question mode entry and exit, `/btw` direct routing, inline card presentation and actions (`Dismiss`, `Stop`, `Clear`), inspector BTW tab layout (`Promote to panel` / `Move inline`), inline/panel draft behavior, and inline fallback when the inspector is not in trailing placement ([Inspector](inspector.md)).
- Does not own: `Cmd+B` global binding and Esc precedence order → [Keyboard](keyboard.md).
- Does not own: slate-teal accent hex values (`#0D9488` / `#2DD4BF`) → [Visual design](visual-design.md).
- Does not own: `/btw` status-line button placement → [Status line](status-line.md).
- Does not own: `BTW` tab hosting inside the inspector → [Inspector](inspector.md).
- Does not own: `sideQuestionLayoutMode` persistence key → [Persistence](../system/persistence.md).
- Does not own: wire protocol, thread state isolation, single in-flight submit guard, and omission of Agent Effort prefix → [Side questions system](../system/side-questions.md), [Agent Effort](../system/agent-effort.md).

## 2. Model

```
Inline layout (default):
+----------------------------------------------------------+
| ┃ [Markdown answer streaming...]                         |  Dismissible card above composer
| ┃ not saved to main context   [Stop] [Clear] [Promote] ✕ |  (teal left rule)
+----------------------------------------------------------+
| [Composer showing side draft when BTW mode active]       |
+----------------------------------------------------------+

Panel layout (inspector BTW tab, trailing placement):
+-----------------------------+
| [ Subagents | BTW ]         |  Inspector tabs
+-----------------------------+
| [Move inline] [Stop] [Clear]|
| Side thread turns...        |
+-----------------------------+
| [Dedicated BTW input]       |
+-----------------------------+
```

- **Inline card**: dismissible card above the composer with rendered Markdown, a teal left rule ([Visual design](visual-design.md)), and the label `not saved to main context`. Includes `Stop`, `Clear`, `Promote to panel`, and `Dismiss`.
- **Inspector BTW tab**: second tab in the trailing inspector next to `Subagents` (no extra column added; see [Inspector](inspector.md)), containing the thread, `Stop` and `Clear` actions, `Move inline`, and a dedicated bottom input.
- **Layout preference**: `sideQuestionLayoutMode` (`inline` by default, including for older state files, or `panel`; persisted in [Persistence](../system/persistence.md)).

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Inline inactive | Default; BTW mode off and card dismissed/empty | Main composer sends to main conversation; no BTW card shown | `Cmd+B`, `/btw` status-line button, bare `/btw`, or `/btw <question>` |
| Inline mode active | `Cmd+B`, `/btw` button, or bare `/btw` in `inline` layout | Composer shows the side-question draft without overwriting the main draft; submitting routes to the side thread | `Cmd+B`, `/btw` button, bare `/btw`, `Esc` (after popover and recording handling), or `Promote to panel` |
| Inline card visible | A side-question turn exists in `inline` layout | Streams Markdown above composer with teal left rule and `not saved to main context`; `Dismiss` hides card without deleting the thread | `Dismiss`, `Clear`, or `Promote to panel` |
| Panel layout | User clicks `Promote to panel` while inspector placement is `trailing` ([Inspector](inspector.md)) | BTW thread moves to inspector's `BTW` tab with dedicated input; main composer continues sending main messages; turns and draft preserved | User clicks `Move inline`, or inspector placement switches to `top` |
| Non-trailing fallback | `sideQuestionLayoutMode` is `panel` and inspector placement is `top` ([Inspector](inspector.md)) | Uses the inline surface without rewriting `sideQuestionLayoutMode` | Inspector placement returns to `trailing` |
| Running question | Side question submitted | Streams answer; `Stop` cancels it (submission gated by [Side questions system](../system/side-questions.md)) | Answer completes, a successful `Stop`, or `Clear` |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| `Cmd+B`, status-line `/btw` button, or bare `/btw` | Root session selected | Toggles Side Question mode |
| `/btw <question>` (case-insensitive) | Typed in composer | Always routes `<question>` to the side thread, never to the main conversation |
| Click `Dismiss` | Inline card visible | Hides the card without deleting the thread |
| Click `Stop` | Side question running | Cancels the running side question; if the stop request fails, the question keeps running, `Stop` stays available, and the failure is shown in the thread ([rule](../system/side-questions.md)) |
| Click `Clear` | Side thread present | Stops a running question if needed and erases the thread |
| Click `Promote to panel` / `Move inline` | Inspector placement is `trailing` (for promote; [Inspector](inspector.md)) | Switches between inline card and inspector BTW tab without losing turns or draft |
| `Esc` | Inline BTW mode active (no open popover, no active recording) | Exits Side Question mode ([Keyboard](keyboard.md)) |

## 5. Edge cases and invariants

- **Draft preservation**: in inline mode, editing a side draft never overwrites the main draft; moving between inline and panel layouts preserves both turns and the side draft.
- **Isolation, concurrency, and Effort rules**: main-transcript isolation, the single in-flight question guard, and omission of Agent Effort prefixing / conversion updates are owned by [Side questions system](../system/side-questions.md) and [Agent Effort](../system/agent-effort.md).
- **Voice integration**: `Cmd+B` can re-route an active voice recording to or from BTW without interrupting it ([Voice](voice.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Composer](composer.md) — shared inline editor and preserved main draft.
- [Voice](voice.md) — BTW routing of active voice recordings.
- [Status line](status-line.md) — `/btw` toggle button.
- [Inspector](inspector.md) — hosts the `BTW` tab alongside `Subagents`.
- [Keyboard](keyboard.md) — `Cmd+B` and Esc precedence.
- [Visual design](visual-design.md) — slate-teal BTW accent vs iris composer accent.
- [Side questions system](../system/side-questions.md) — wire protocol and runtime-only isolation.
- [Persistence](../system/persistence.md) — `sideQuestionLayoutMode` storage.
- [Markdown and media](conversation/markdown-and-media.md) — bot links in answers.
