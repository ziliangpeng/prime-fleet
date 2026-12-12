# Sending

Coordinates user-initiated message delivery over the daemon `prompt` command, pending-send
tracking, session-identity guards, and wake-then-send for offline rows.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `SessionSender`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: prompt wire command and delivery mode, local pending-send tracking by bubble ID,
  provisional and live-only rekey of in-flight sends, rebirth isolation for send results, and
  wake-then-send sequencing.
- Does not own: composer key bindings, draft input, and error-line UI →
  [ui/composer.md](../ui/composer.md); dwell wake state machine → [waking](waking.md); Agent Effort
  wire prefixing and pre-send thinking updates → [agent-effort](agent-effort.md); pending bubble
  reconciliation → [conversation-model](conversation-model.md).

## 2. Model

Each local send is tracked by its pending bubble's ID, independently of the pending bubble's UI
lifetime, bound to the original session identity (`sessionId` or provisional key) that initiated it.

## 3. States and transitions

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Idle | No send in flight for the row | Accepts user-initiated sends | User submits text, quick reply, or voice transcript |
| Waking | User sends to an offline row | Wakes the row automatically ([waking](waking.md)) and shows `waking…` | Row comes online (proceeds to Sending) or wake fails (enters Failed) |
| Sending | Target session is online | Runs any required pre-send Effort update ([agent-effort](agent-effort.md)), then dispatches daemon `prompt` | Daemon accepts send (Reconciling) or rejects/errors (Failed) |
| Reconciling | `prompt` accepted | Keeps pending bubble until matched in transcript ([conversation-model](conversation-model.md)) | Echo matched or session replaced |
| Failed | Wake, pre-send update, or `prompt` fails | Restores original typed draft if no new draft was entered and shows an error line on the sending row (only if still the same session) | User edits or retries |

## 4. Interactions and contracts

### Wire command and mode

- Send genuine user messages through the daemon's `prompt` command with `queueIfBusy: true` and
  `streamingBehavior: steer`.
- Composer sends, quick replies, and voice transcripts all send as `steer` (delivered into any
  running turn).
- Messages arrive at the target as genuine user messages (`role: user` without an agent header),
  never as agent-to-agent messages.
- For non-slash prompts, Agent Effort prefixing (`[agent-effort: interactive|balanced|deep]`) and
  pre-dispatch conversion thinking updates (`set_thinking_level` before `prompt`) are governed by
  [agent-effort](agent-effort.md).

### Wake-then-send

- Sending to an offline row wakes it automatically and shows `waking…` while waiting to dispatch.

## 5. Edge cases and invariants

- **Never `prime-agent send`:** `prime-agent send` is not used because it delivers an agent-to-agent
  message.
- **Never `append_custom_message`:** sending never uses `append_custom_message`.
- **User-initiated only:** wake, attach, and roster refresh never send messages by themselves
  ([invariants](../invariants.md)).
- **Pending-bubble ID tracking:** track each local send by its pending bubble's ID, independently of
  the bubble's lifetime.
- **Provisional and live-only rekey:** when the roster confirms a provisional Sessions row under its
  durable ID during an in-flight send — even if an earlier listing showed only its live ID — the
  sending indicator, pending bubble, and send result follow it to the confirmed row, where
  completion clears the guard and reconciles pending state. A live-only roster row also rekeys when
  the next roster replaces it with a single durable row for the same live worker.
- **Rebirth isolation:** apply send completion state, draft restoration, and error lines only to the
  same session, never to a reborn bot replacement that reuses the row key.

## 6. Unshipped approved targets

- **Target T4 (not shipped).** If a bot's saved explicit Agent Effort preference has not yet been
  applied when a main send starts, resolve and apply it on the confirmed live target and its current
  model before `prompt` dispatch under the supported-level and identity checks in
  [agent-effort](agent-effort.md). Listed in [targets](../targets.md).

## 7. Related components

- [daemon-client](daemon-client.md) — transports `prompt` commands and preserves protocol baseline.
- [waking](waking.md) — wakes offline rows before dispatch.
- [agent-effort](agent-effort.md) — owns wire prefixing, conversion updates, and Target T4.
- [conversation-model](conversation-model.md) — reconciles pending bubbles against transcript echoes.
- [identity](identity.md) — defines session identity, rebirth, and provisional rekey lifetimes.
- [ui/composer.md](../ui/composer.md) — triggers sends and renders restored drafts and error lines.
