# Continue sending

Guards the manual Continue command after a settled provider failure. Continue is available without opting in to Rebirth.

| | |
|---|---|
| Parent | [Sending](../sending.md) |
| Subpages | None |
| Code | `FleetCore`: `FleetViewModel`, `SessionSender`, `DaemonClient` |

## 1. Purpose and boundaries

- Owns: the fixed prompt, positive idle and local-work admission, one-shot handoff, and delivery outcomes.
- Does not own: [terminal episode evidence](../conversation-model.md#continue-failure-evidence), [attachment identity](../identity.md#continue-attachment-identity), [presentation](../../ui/conversation.md), or the daemon’s own retry policy.

## 2. Model

Explicitly activating Continue may send one newly authored genuine user prompt:

> Continue from where you left off.

Send a daemon `prompt` with the exact prompt text above, `streamingBehavior: followUp` and `queueIfBusy: true` to the captured online root. No failed input, output, error payload, attachment, quote, draft, or agent-to-agent metadata is sent or edited. This action never invokes wake-then-send.

## 3. States and transitions

| State | Transition |
|---|---|
| Waiting for idle | A settled eligible episode needs later strict raw idle evidence and no conflicting work. |
| Available | A qualifying sample and no veto permit explicit activation. The activation claims that specific offer before awaiting anything. |
| Claiming | Run normal preflight and handshake, then one strict live-only `list` (`all: false`) on the sending connection. Recheck eligibility and hand off at most once. |
| Not sent | A pre-dispatch block or correlated explicit refusal proving non-admission may allow another activation only for the same still-eligible failure. |
| Consumed | Acceptance or uncertain delivery consumes the episode. ACK is acceptance, not completion. Partial writes, timeout, cancellation after handoff, missing or mismatched replies, and unknown refusals cannot re-arm it. A new episode may qualify independently. |

## 4. Interactions and contracts

- Use successful raw daemon samples with their request start time, not cached sidebar projections,
  row names, or an absent working indicator. Presentation uses the roster cadence independently
  of whether a FleetOS roster exists. Both reads must start after the terminal boundary and the
  receipt of the latest conflicting reply for the same attachment. A busy, queued or parked reply
  invalidates an outstanding claim on first receipt even if its request started before an already
  observed idle read. A reply to a request started before attach cannot prove idle or replace the
  binding, but explicit work on the exact bound worker still vetoes. A duplicate delivery does
  not create another conflict. Admission requires a correlated explicit response with valid
  `data.sessions` after hello and preflight.
- Require a unique ready exact root matching both ID axes and worker instance, explicit idle
  activity and false work flags, no compaction or quota parking, and complete empty action lanes
  with no active action. A [lineage-bearing root](../roster.md#session-identity-in-the-projection)
  can qualify in the attach summary, roster sample and final live-only read; lineage does not relax
  the identity or idle checks. Only the roster read may ignore a recognizable saved alias that
  does not occupy the live ID. Such an alias blocks when it appears on the live-only read; a
  conflicting or malformed possible collision blocks either read. No second polling loop or
  descendant lookup.
- Gate both surfaces on same-root local recording, transcription, settings, lifecycle and main
  send work, and observed [side-question work](../side-questions.md#separate-daemon-attachment).
  A running side question invalidates existing Continue evidence for that root; settlement alone
  cannot replace it. With the [Rebirth opt-in](../../ui/status-line.md#5-edge-cases-and-invariants),
  list-based retirement of shared side-question evidence also affects Continue. The accepted
  replaced-worker ACK limitation in the opt-in requirements applies to that shared marker.
  The opt-in can also reattach on a verified worker replacement, discarding the prior attachment's
  Continue episode. Track ordinary main sends through preflight, RPC and unresolved delivery across
  visual bubble, detach, and alias changes. Track a handed-off Continue through unresolved delivery
  the same way. A causally matched echo of the plain text wire input (not flattened display text
  from input with attachments), conclusive settlement, or proven non-admission may retire delivery
  evidence. An ACK, idle list, vanished bubble or generic error alone cannot. A verified live echo
  must match exactly one pending prompt and does not cancel its own run. On root attachment,
  verified snapshot history for the same durable session (or the same live route for a send without
  a known durable ID) may retire delivery evidence after its send RPC has settled. A snapshot
  witness must be no older than dispatch at daemon millisecond precision. Each distinct witness can
  retire only one record, not one per matching prompt; a row and a live echo with the same text,
  kind, and millisecond are one witness within the same store while matching delivery evidence
  remains unresolved. A Continue handoff with an unknown outcome consumes the original episode; it
  is not a refusal or permission to resend. Without a matching echo, only its outstanding-delivery
  veto may also retire after a new eligible live failure observed after that outcome, followed by
  two distinct successful raw roster reads proving the currently verified ready root idle on the
  same durable and live route, with complete empty action lanes. The second read must start after
  receipt of the first; attach changes, invalidation, or conflicting work break the proof. This
  fallback does not apply to acknowledged Continue or ordinary sends. These rules do not depend on
  the Rebirth opt-in. Rebirth keeps its own
  [pending-delivery evidence](../sending.md#4-interactions-and-contracts) for the same prompts;
  settling one record never settles the other.
- Any newer conflicting work or known root Stop invalidates the old claim. Recheck token, attachment, settings and work in the same main-actor turn as the one handoff, only with the attachment buffer drained and no known disconnect. Socket writes stay off the main actor. A stale closure or completion cannot activate or restore a different offer.

## 5. Edge cases and invariants

- No automatic sends, prompt or transport retry, cross-client deduplication, or persistent recovery. No wake RPC, steering, queue clearing, or model switch.
- Idle and Stop are sampled checks, not atomic guarantees. Unexposed remote work or Stop can race validation; daemon routing can queue, rebind or wake after handoff. Fleet does not follow a replacement itself. An unqualified or unobserved failure still leaves the ordinary composer usable.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Conversation pane](../../ui/conversation.md) — tail control and outcome text.
- [Conversation model](../conversation-model.md#continue-failure-evidence) — settled provider failure evidence.
- [Identity](../identity.md#continue-attachment-identity) — verified in-memory attachment lifetime.
