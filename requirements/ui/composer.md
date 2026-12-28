# Composer

The multi-line message editor below the main transcript, with send controls, **OK** quick reply, Quote Selection, and per-row draft restoration.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | [Popovers](composer/popovers.md) |
| Code | `PrimeFleet`: `QuietInstrumentComposer`, `ComposerTextEditor`, `TranscriptSelectionQuoter`; `FleetCore`: `QuoteFormatter`, `SessionSender` |

## 1. Purpose and boundaries

- Owns: editor key bindings (Return, Option/Shift/Control/Command+Return, IME guard), absence of a steer/follow-up key hint, inline `waking…` and send-failure states, draft restore on failure, **OK** quick reply, and Quote Selection UI.
- Does not own: slash-command and bot-mention popovers → [Popovers](composer/popovers.md).
- Does not own: voice `Multi` toggle, Mic / Stop control, recording strip, and unsent-clips bar → [Voice](voice.md).
- Does not own: Side Question mode and inline BTW card → [Side questions](side-questions.md).
- Does not own: global shortcuts (`Cmd+K`, `Cmd+'`, `Esc`, Tab cycle) → [Keyboard](keyboard.md).
- Does not own: pending bubble display and `steer` / `follow-up` tags → [Transcript](conversation/transcript.md).
- Does not own: wire send pipeline, genuine user-message guarantee, and offline wake coordination → [Sending](../system/sending.md), [Waking](../system/waking.md).

## 2. Model

```
+----------------------------------------------------------+
| [Inline error line or "waking…" when active]             |
| +------------------------------------------------------+ |
| | Multi-line text editor (per-row in-memory draft)     | |
| +------------------------------------------------------+ |
| [OK]                              [Mic / Stop]  [Send]   |
+----------------------------------------------------------+
```

- **Editor**: multi-line input field keeping a per-row draft in memory while the app runs ([Identity](../system/identity.md)). Keeps the iris accent ([Visual design](visual-design.md)).
- **OK quick reply**: one-click button that sends `OK` as steer without touching the unsent draft; hidden while recording ([Voice](voice.md)) and while inline Side Question mode is active ([Side questions](side-questions.md)); takes keyboard focus as the Tab cycle's stop right after the voice button ([Keyboard](keyboard.md)).
- **Voice slot**: Mic button or Stop control ([Voice](voice.md)).
- **Send button**: submits the current draft as steer.
- **No key hint**: the composer does not display a steer/follow-up key hint.
- **Floating Quote button**: shown when transcript text is selected for Quote Selection.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Idle / editing | Selected root session is ready | Multi-line editor with row's draft, **OK**, Mic (when voice enabled), and **Send** | User sends, starts recording, enters inline BTW mode, or switches row |
| Waking on send | User submits (or clicks **OK**) to an offline row | Shows `waking…` while the wake runs ([Waking](../system/waking.md)) | Wake finishes and send proceeds, or fails |
| Preparing delivery | A send waits for a live refresh of a saved copy | Send, **OK**, and Mic start are disabled for the sending row; the editor stays editable. An active recording can still be stopped. | The send hands off and completes, or admission refuses or times out |
| Send failed | Send fails | Restores the original typed draft if no new draft was entered, and shows an error line on the sending row | User edits/retries or switches row |
| Recording | Voice recording active | **OK** button is hidden; Mic slot becomes **Stop** ([Voice](voice.md)) | Recording stops or is cancelled |
| Inline BTW mode | Side Question mode active in inline layout | Editor shows the side-question draft without overwriting the main draft ([Side questions](side-questions.md)) | User exits BTW mode or promotes to panel |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| `Return` / `Option+Return` / **Send** button | No active IME composition and no open popover intercepting `Enter` | Submits the current draft as **steer** when allowed. Only in main mode, when the text draft is empty after trimming, can it fall back to sending ready unsent voice clips ([Voice](voice.md)). A non-empty draft never falls back, even when its own send is blocked. |
| `Shift+Return` / `Shift+Option+Return` | Editor focused | Inserts a newline |
| `Control+Return` | Editor focused | Inserts a line break (AppKit binding) |
| `Command+Return` | Editor focused | Does nothing (AppKit binding) |
| `Return` during IME composition | Input method (e.g. Chinese IME) has active marked text | Does not send; lets IME commit text |
| Programmatic draft update during IME composition | The active draft changes while marked text is active — its text or its source identity (the row's draft identity plus composer mode; e.g. an inline BTW toggle between two empty drafts). A row rekey (provisional row gaining its durable key, verified bot rename, bot tab reclassification) keeps the identity, so it is not a draft switch. | The editor never overwrites the composing text view and never reads its string into the draft; the update is queued (last-wins) and applied when the composition ends — on the commit's change notification, or the next update pass. The queued draft wins over the committed composition text, which belonged to the pre-switch draft. An ordinary composition (no draft change) still commits normally, including an IME that commits and immediately recomposes in one key event; a rekey mid-composition preserves the in-flight segment because the identity followed the row. |
| Click **OK** (or native button press while keyboard-focused) | Root session selected, not recording | Sends `OK` as steer, automatically wakes an offline target if needed, and leaves the unsent draft untouched; gaining focus alone never sends ([Keyboard](keyboard.md)) |
| Edit › `Quote Selection` (`Cmd+'`) or floating `Quote` button | Transcript text is selected | Appends selection as a Markdown blockquote and moves focus to the end of the draft; repeatable to answer multiple quotes in one message |

## 5. Edge cases and invariants

- **Rebirth isolation on failure**: send results never update a reborn replacement session's draft or error line ([Identity](../system/identity.md)).
- **Quote Selection safety**: Quote Selection never quotes text from editable fields and never leaves changed clipboard contents behind.
- **Quote pill identity**: the floating Quote pill is bound to the session and the row epoch it captured ([Conversation model](../system/conversation-model.md#transcript-replacement)). A change of either closes the pill, and a click with stale values does nothing; a plain re-projection closes it only when the selection no longer reads the same captured text.
- **Per-row drafts**: drafts stay per sidebar row in memory while the app runs and are not overwritten by **OK** quick replies or inline BTW drafts.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Popovers](composer/popovers.md) — slash-command and bot-mention popovers.
- [Voice](voice.md) — `Multi` toggle, Mic / Stop slot, unsent-clips bar, and voice clip bubbles.
- [Side questions](side-questions.md) — inline BTW draft sharing and card above composer.
- [Keyboard](keyboard.md) — `Cmd+K`, `Cmd+'`, `Esc`, and Tab cycle.
- [Sending](../system/sending.md) — wire send pipeline and failure handling.
- [Waking](../system/waking.md) — automatic wake when sending to an offline row.
