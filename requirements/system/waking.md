# Waking

Selection-dwell and immediate-wake state machine for bringing offline sessions and bots online through the daemon.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `WakeCoordinator`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: the offline selection-dwell timer, immediate wake triggers, per-kind daemon wake commands, failure/retry rules, and the no-manual-wake-control rule.
- Does not own: countdown, waking, and error UI rendering → [Conversation](../ui/conversation.md).
- Does not own: message dispatch after a wake finishes → [Sending](sending.md).
- Does not own: holding saved voice clips back while history is unloaded → [Voice](voice.md).
- Does not own: offline subagent child views (summary only, never woken) → [Subagents](subagents.md).
- Does not own: session identity and rebirth detection → [Identity](identity.md).

## 2. Model

Inputs:

- Currently selected sidebar row and active sidebar tab (`B`, `S`, `L`, `C`) from [Roster](roster.md).
- Row liveness (online vs. offline), row kind (bot vs. plain session), and `sessionFile`.
- Immediate wake signals from [Sending](sending.md), [Voice](voice.md) recording start, and the conversation Retry action.
- Rebirth notifications from [Identity](identity.md).

Outputs:

- Dwell state (`idle`, `dwelling` with remaining seconds, `waking`, `failed` with error message) observed by [Conversation](../ui/conversation.md).
- Daemon wake command (`openSavedSession` or `create`) and subsequent session attach via [Daemon client](daemon-client.md).

## 3. States and transitions

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Idle | Row is online, app launches with a restored selection, or dwell is cancelled | Nothing; online rows never schedule a dwell | User selects an offline row, switches to a list whose selected row is offline, or triggers an immediate wake |
| Dwelling | User selects an offline row in any tab, or switches to a tab whose selected row is offline | Runs a `1 s` countdown without waking or sending | Countdown reaches `0` (→ Waking); user selects another row, switches sidebar tabs, or row comes online (→ Idle); user sends a message or starts a voice recording (→ Waking immediately) |
| Waking | `1 s` dwell completes, user sends to an offline row, user starts a voice recording on an offline row, or user activates Retry after failure | Cancels any active dwell; wakes the target through the daemon without sending a message; attaches the selected row on success | Wake succeeds and row attaches (→ Idle); wake fails (→ Failed); bot is reborn while wake is in flight (result discarded, → Idle) |
| Failed | Daemon wake command fails | Holds the error for the conversation pane's Retry action; never auto-retries | User activates Retry (→ Waking immediately); user selects another row and later selects this row again (→ Dwelling); row comes online (→ Idle) |

## 4. Interactions and contracts

### Wake commands by row kind

| Row kind | Daemon command | Notes |
|---|---|---|
| Bot | `openSavedSession` | Resumes the saved bot session through the daemon the same way the terminal UI resumes a saved session. |
| Plain session | `create` with the list row's `sessionFile` | Resumes the saved session file through the daemon. |

### Coordination with sending and voice

- A dwell wake never sends a message; on success the selected row attaches to the live session as after a send-wake ([Sending](sending.md)).
- Sending to an offline row or starting a voice recording for an offline row cancels any active dwell and starts the wake immediately.
- Voice transcription may run in parallel while a wake is in flight, but delivery waits for the in-flight wake to finish rather than racing it ([Voice](voice.md)).
- For the Rebirth exception to wake-then-send, see [Sending](sending.md#4-interactions-and-contracts).

## 5. Edge cases and invariants

- **No launch dwell**: a selection restored at app launch does not start a dwell by itself; the user must select a row or switch lists.
- **Fast scanning wakes nothing**: selecting another row, switching sidebar tabs, or the row coming
  online cancels the pending dwell immediately. A tab change, including via
  [Quick search](../ui/sidebar/quick-search.md), starts a fresh dwell for the selected offline row
  if no wake is in flight, even when both tabs show the same session or bot (a session projected
  into Bots, a Long Running bot projected into Bots). Switching presentations of
  that row does not cancel its in-flight wake.
- **No auto-retry on failure**: a failed wake never retries automatically, and a roster refresh must not restart the dwell. Reselecting the row later (selecting another row, then back) starts a fresh `1 s` dwell; Retry wakes immediately. A tab reclassification that changes the selected row's canonical list also cancels its pending dwell: the row stays selected but asleep until it is reselected, sent to, or recorded for.
- **One wake per row**: a second wake request for a row is ignored while its wake is in flight. If a
  tab move or a rename brings two in-flight wakes to one row, the wake for the row's current session
  keeps the row: only its end leaves Waking, and voice delivery waits for it. The other wake keeps
  running but no longer changes the row's waking state, and its result applies only to its own session.
  This holds for wakes started by the dwell, Retry or the mic. A send-wake is not tracked this way:
  a send-wake sharing the row with a tracked wake can leave Waking early or late, and two send-wakes
  on one row leave Waking when the first one ends.
- **Rebirth isolation**: a wake already in progress when a bot is reborn cannot attach the old transcript or display a wake error in the replacement session ([Identity](identity.md)).
- **No manual wake controls**: there is no wake button, no `"Wake"` context-menu item, and no double-click wake.
- **Subagents never wake**: offline subagent children show a read-only summary page only ([Subagents](subagents.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [Transcript cache](transcript-cache.md) — removal and lifetime of in-memory copies.

- [Conversation](../ui/conversation.md) — renders the live dwell countdown, waking state, and Retry error surface.
- [Sending](sending.md) — triggers immediate wake-then-send and shares the wake-and-attach path.
- [Voice](voice.md) — triggers immediate wake on recording start and holds clips until history loads.
- [Identity](identity.md) — detects rebirth so in-flight wakes never leak into a replacement session.
- [Subagents](subagents.md) — offline children remain summary-only and never enter the wake flow.
