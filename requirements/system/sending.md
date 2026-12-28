# Sending

Coordinates user-initiated message delivery over the daemon `prompt` command, pending-send
tracking, session-identity guards, and wake-then-send for offline rows.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | [Continue](sending/continue.md) |
| Code | `FleetCore`: `SessionSender`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: prompt wire command and delivery mode, local pending-send tracking by bubble ID,
  provisional and live-only rekey of in-flight sends, rebirth isolation for send results,
  wake-then-send sequencing, and confirmed Rebirth request delivery (guarded prompt, busy
  predicate, post-handshake final admission, delivery-mode and online-only exceptions, duplicate
  admission, and outcome phases). The separate [Continue](sending/continue.md) action has its own admission contract.
- Does not own: composer key bindings, draft input, and error-line UI →
  [ui/composer.md](../ui/composer.md); dwell wake state machine → [waking](waking.md); pending
  bubble reconciliation → [conversation-model](conversation-model.md); Rebirth item placement, eligibility
  visibility, dialog copy, and request status wording → [ui/status-line.md](../ui/status-line.md);
  strict Rebirth identity proof and request-state lifetime → [identity](identity.md).

## 2. Model

Each local send is tracked by its pending bubble's ID, independently of the pending bubble's UI
lifetime, bound to the original session identity (`sessionId` or provisional key) that initiated it.
A confirmed Rebirth request reuses this pending-delivery path, tracked by the original durable
identity plus its own single-request guard (see Interactions).

## 3. States and transitions

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Idle | No send in flight for the row | Accepts user-initiated sends | User submits text, quick reply, or voice transcript |
| Waking | User sends to an offline row | Wakes the row automatically ([waking](waking.md)) and shows `waking…` | Row comes online (proceeds to Sending) or wake fails (enters Failed) |
| Sending | Target session is online | Dispatches daemon `prompt` | Daemon accepts send (Reconciling) or rejects/errors (Failed) |
| Reconciling | `prompt` accepted | Keeps pending bubble until matched in transcript ([conversation-model](conversation-model.md)) | Echo matched or session replaced |
| Failed | Wake or `prompt` fails | Restores original typed draft if no new draft was entered and shows an error line on the sending row (only if still the same session) | User edits or retries |

## 4. Interactions and contracts

### Wire command and mode

- Send genuine user messages through the daemon's `prompt` command with `queueIfBusy: true` and
  `streamingBehavior: steer` by default.
- Composer sends, quick replies, and voice transcripts all send as `steer` (delivered into any
  running turn). [Rebirth](#rebirth-requests) and [Continue](sending/continue.md) are the two
  explicit non-steering exceptions.
- Messages arrive at the target as genuine user messages (`role: user` without an agent header),
  never as agent-to-agent messages. The wire text is exactly the drafted message — no prefixed
  metadata line is added.

### Wake-then-send

- Sending to an offline row wakes it automatically and shows `waking…` while waiting to dispatch.

### Sending from a saved transcript

- At the button or key press, capture the original row and durable ID, known live and worker IDs,
  model provider/ID if known, settings revision, and mode. A typed send captures its text, clears
  that draft and shows a preparing bubble immediately. **OK** captures `OK` and never clears a draft.
  A batch captures the ready clip IDs and transcripts; new clips are not added to that send, and
  discarding or changing a captured clip before handoff cancels the send. Voice routing and Clip
  Retry follow [Voice](voice.md). Side questions do not use this path.
- A send from a saved copy has a single-use token. It stays bound during transcription, then
  waits for a verified attachment and becomes ready for exactly one durable, live, worker and
  attachment-generation tuple. The guard stays in force even after the transcript goes live.
  An offline send binds only after the open call returns a live ID and a proven attach for that ID
  is committed. An unknown model binds only from matching provider/ID in the snapshot state and summary.
- Another canonical root, rebirth, Archive, Retire, quit, cancellation, model/settings or worker
  change, revocation, loss of the bound connection, or a superseding attach once ready refuses the token.
  The same root in another tab or a child view is not another root. An attach failure or rejection
  while waiting refuses delivery. A failure before delivery started can be followed by a fresh attach.
- The row unlocks once on refusal. The ten-second monotonic limit starts at delivery for online
  rows and at open completion for an offline delivery; it bounds admission/UI, not the transport.
  A late open or late validation cannot revive a refused token. Only an explicit new press retries.
- The per-durable-session settings revision increments when a model or thinking choice is made,
  even if the roster has not changed. A running model switch blocks admission. A thinking write
  started before the press must finish within the admission limit.
- Open one short connection; prepare the prompt off the main actor and then `list(all: false)` on
  that connection. Require an explicit successful raw response without `errorInfo` and exactly
  one row matching either ID. That row must have both exact IDs, the exact ready worker, the root
  proof used for a full attach, and the bound model provider and ID. Check token, settings, clips
  and attachment again in the main-actor turn that attempts handoff.
- Revocation is recorded at attachment gate ingress, even while frames are held or queued.
  Disconnect, daemon closing, binding away from that live ID, attach/detach/close/replace/resync
  for that live ID (or unaddressed), and unknown named generations of it revoke permanently.
  Earlier generations and ordinary frames do not. Under the gate lock, check the mark, capture
  the [echo boundary](conversation-model.md#pending-reconciliation) and enqueue the prepared bytes.
  No serialization or socket I/O happens there. Only actual handoff records delivery, Continue,
  Rebirth evidence and trace. A denied preparation is discarded and the connection closes.
- Before handoff, refusal shows `Not sent: the conversation could not be refreshed.` (the existing
  settings-change message applies to a settings change). A typed draft is restored only on its
  original row and only when empty. **OK** leaves the draft alone. A single clip stays playable
  with Retry; batch clips stay ready and unsent. After handoff, a missing acknowledgment is
  uncertain delivery and never claims the message was not sent.

### Rebirth requests

- **One genuine user prompt on explicit confirmation.** Explicitly confirming the rebirth dialog
  counts as a user-initiated send. The request is one plain non-slash user prompt through the
  ordinary `prompt` pipeline; never `prime-agent send`, `append_custom_message`, a seeded
  draft, or an automatic send. The prompt text is:

  > Use the installed FleetOS fleet-bot Rebirth procedure on this current active root session only.
  > First read the FleetOS lifecycle rules and verify that your durable session ID is the active
  > FleetOS roster entry for this bot. If you cannot verify that, or if work would be interrupted,
  > take no action and report why. Do not convert, create, rename, or stop anything as a fallback.
  > If the installed Rebirth procedure is inconsistent or a step fails, stop the procedure and
  > report the blocker; do not improvise or roll back.

- **Delivery mode and online-only exception.** A Rebirth request sends with `streamingBehavior:
  followUp` and `queueIfBusy: true` — a narrow exception to the ordinary `steer` mode; see also
  [Continue](sending/continue.md). If work starts after final admission, the request queues behind
  the running turn instead of steering into it. The app path is online-only: Fleet issues no wake RPC and never
  uses its wake-then-send path ([waking](waking.md)); a validation failure sends nothing. After
  local admission, external lifecycle changes can still race daemon routing: the daemon can
  rebind a stale live ID, auto-wake its saved session, or switch stores under the same live ID.
  `followUp` is not an atomic idle-only guarantee — other clients can act after the final read —
  so the prompt itself tells the bot to re-verify identity and work before any lifecycle action;
  this makes the request non-interrupting, not race-free.
- **Busy predicate.** A Rebirth request requires a healthy matched identity plus affirmative idle
  evidence; absent list activity or an unmatched or broken attachment blocks the request
  instead of passing as idle. An attachment must supply the requested live ID on the daemon
  response and matching raw snapshot, state and summary identities. Use `summary.activity`,
  the summary work flags and the state flags/queue, not a synthetic `state.status`. A synthesized
  ID, conflicting identity or missing or unknown work proof cannot authorize Rebirth. Busy means any
  evidence of work: live attached conversation work; roster activity flags (`isStreaming`, running
  tools or bash, compacting, quota parked); root or descendant tree activity or advertised running
  descendants; any queued, steering, or follow-up entries; a wake or local send with a pending
  main prompt in flight for the durable session, even if the sidebar row changed;
  model or preflight admission already underway; a recording, transcription (including a spoken
  side question before it is submitted), voice send, or running side question on this session;
  or an existing Rebirth request for the durable ID.
  The roster-level working helper alone is not the predicate (an attached-idle status does not
  override roster working flags here, and the helper omits the sources above), and an attach-time
  activity snapshot is not a perpetual busy veto — busy is re-evaluated from current evidence. An
  idle registered heartbeat, an unsent text draft, and saved unsent voice clips are not busy.
  A fresh attach header reporting work, a cursor-accepted `rlm_child_update` reporting a running
  child, root `bash_start`, a `compaction_summary_delta` continuing compaction,
  a `session_action_update` without proven empty actions, or
  cursor-accepted `message_start` / `message_end` delivery of a user prompt, heartbeat firing
  (`heartbeat_prompt` or legacy `heartbeat`), or injected kernel notice (`async_bash_completion`
  or `factory_progress_notice`) vetoes admission even if the final list was idle. For
  that attachment, only a later authoritative list started after the observation and proving the
  root and descendants idle supersedes it, including a compaction whose end was not emitted.
  A cursor-accepted `auto_retry_start` is separately
  busy until `auto_retry_end` or a later positive-idle list; `agent_end` alone does not clear it.
  See [side questions](side-questions.md) for live-work
  evidence when the user clears or aborts a side question. Overlapping Retire or Archive claims
  veto admission for the matching identity even after a row changes; see [session lifecycle](session-lifecycle.md)
  for their lifetime. Unresolved delivery of a handed-off [Continue](sending/continue.md) prompt
  is also a same-root veto for both presentation and final admission. It follows the
  pending-delivery settlement rules below, independently of Continue's own delivery record.
- **Atomic claim.** On explicit confirmation, a single-use request token (bot name, durable ID,
  live ID) is consumed and the in-memory request guard for the durable ID is claimed in one
  main-actor transaction before the dialog dismisses or any task launches. A second activation or
  a late dismissal callback cannot consume a claimed token, and the request is never retargeted by
  name, row key, display label, or whatever row is selected after a suspension.
- **Post-handshake final admission.** The request reuses the ordinary pending-delivery path with an
  expected identity, online-only scope, no draft to restore, and the Rebirth delivery mode (never a
  quick-reply path that resolves the current selection and wakes offline targets). A narrow
  one-shot admission hook in the shared transport — after connection and `daemon_hello`,
  immediately before the `prompt` write — revalidates the latest active roster and the unique
  exact live root ([identity](identity.md)) with one read-only live list on the already connected
  client plus a fresh read-only roster identity read off the main actor, and no silent fallback to
  last-good evidence; missing or invalid status or queue information in that fresh evidence
  blocks. That fresh list is also the source for root, descendant, and queue work evidence at
  admission. Then after all awaits re-check the model, selected identity, latest attached,
  roster, queue and local
  activity and the request token on the main actor. A cursor-accepted `service_tier_changed`
  invalidates a staged request as a settings change, not as a new turn. Ignore only this
  request's own pending bookkeeping, not competing sends. Match local work by its known durable ID or its exact live
  worker ID, matching each on its own axis, so a live-only row becoming a bot does not hide work.
  Local work with neither ID (a pending open or voice capture/processing) blocks admission until
  it acquires identity or ends, even if a separate wake already ended. A saved path is not a
  Rebirth routing identity.
  An ordinary prompt can remain pending after ACK. For the Rebirth veto, retain delivery evidence
  across projection changes until the same worker/store sends a matching echo or verified attach
  history contains a distinct one. The durable store remembers spent witnesses while any send
  for it remains pending, even when its worker changes. Each witness must be no older than dispatch at daemon millisecond
  precision and can retire only one pending send. Rows with the same text and millisecond are one
  witness, whether seen as a live start, its end, a replay, or history, and across reattachment. A
  snapshot has no stable entry IDs; only after it actually contains indistinguishable duplicate
  rows may the affected ACKed send also retire on a strictly idle list started after the ACK
  and that observation. A verified successor can supply a matching echo before the local RPC
  finishes; the outstanding RPC remains a separate veto. Positive stopped-worker evidence from a
  list started after dispatch, a matching explicit killed notice after the RPC settled, or proven
  non-admission can retire a record. Other close notices and open RPCs do not prove cancellation;
  detached bubble heuristics and generic connection
  errors cannot. Ordinary and Rebirth prompts use the same definitive non-admission classification;
  the ordinary send error and draft recovery are unchanged. A slash command can echo its original text in
  `session_slash_command` and a skill
  can expand the submitted text. Slash/skill input can retire on ACK followed by a strictly idle
  list started after ACK, even without either echo.
  For a pending prompt with ACK, a same-worker accepted queue update with complete, consistent
  lanes that omit the prompt can also be a witness, but only when a strictly idle list starts
  after both that update and ACK. Missing or invalid lanes cannot supply this evidence.
  The visible bubble is not a separate veto once the delivery evidence has been retired.
  The final gate grants a one-time handoff to the off-main socket writer synchronously in that
  same main-actor turn, and only while the attachment event buffer is drained and no disconnect
  callback is pending. There is no separate awaited call to start sending after validation.
  A change after the handoff can still race the socket write.
- **Outcome phases and request guard.** The shared transport carries the request's phase, not an
  error string: `preHandshake` (connection setup), `preAdmission` (settings or final local admission
  before the prompt), `daemonRefusal` (a verified matching refusal that explicitly means not
  admitted), `postDispatchUnknown` (partial write, cancellation, timeout, or lost response once
  the `prompt` write is attempted), or `accepted`. Only proven non-dispatch or non-admission releases
  a guard by delivery outcome. After `accepted` or `postDispatchUnknown`, the user may explicitly
  dismiss the request for its original durable ID once the same strict identity and idle check
  passes again, including a healthy matching attachment and current roster proof. A later request
  requires a new confirmation. Dismissal does not prove the earlier request completed or failed;
  another confirmation can send a second prompt even if the first arrived. There is no auto-retry,
  timeout-as-success, or interpretation of assistant text. Retire blocked by a handed-off Rebirth
  request reports the reason; it does not release the guard.
  [Identity](identity.md#rebirth-request-identity) owns the roster transition release rule. Until
  explicitly released, the in-memory guard is retained across ACK, echo, turn end, worker unload
  or restart, transient roster failures, and tab movements; it cannot dedupe other clients or app
  restarts and never transfers to a same-name replacement. There is no success toast: a roster
  replacement is observed state, never proof this request caused it.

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
- **Rebirth request bookkeeping:** the pending bubble is ordinary send bookkeeping, not the
  request guard. See [session lifecycle](session-lifecycle.md) for the bot/app boundary and
  [status line](../ui/status-line.md#5-edge-cases-and-invariants) for the Rebirth opt-in.

## 6. Unshipped approved targets

None.

## 7. Related components

- [daemon-client](daemon-client.md) — transports `prompt` commands and preserves protocol baseline.
- [waking](waking.md) — wakes offline rows before dispatch.
- [conversation-model](conversation-model.md) — reconciles pending bubbles against transcript echoes.
- [identity](identity.md) — defines session identity, rebirth, and provisional rekey lifetimes.
- [session-lifecycle](session-lifecycle.md) — rebirth is requested, not performed by the app.
- [ui/status-line.md](../ui/status-line.md) — Rebirth item visibility, confirmation dialog, and request status wording.
- [ui/composer.md](../ui/composer.md) — triggers sends and renders restored drafts and error lines.
