# Conversation model

Projects daemon attach snapshots and live session events into transcript items, strips the wire
Agent Effort prefix, reconciles pending bubbles, and anchors subagent spawn lines.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `Conversation`, `FrameCoalescer` |

## 1. Purpose and boundaries

- Owns: snapshot and live-event projection into transcript items, leading Agent Effort line
  stripping and metadata retention, pending-bubble reconciliation, and subagent spawn line data
  sources.
- Does not own: daemon attach/reconnect lifecycle → [daemon-client](daemon-client.md); prompt wire
  dispatch and send-ID tracking → [sending](sending.md); Agent Effort prefix generation →
  [agent-effort](agent-effort.md); transcript bubble and spawn line rendering →
  [ui/conversation/transcript.md](../ui/conversation/transcript.md); latency trace echo comparison →
  [diagnostics](diagnostics.md).

## 2. Model

Inputs:
- Daemon attach snapshot and live session events (`DaemonClient`).
- Pending local sends (bubble ID, clean text, wire Agent Effort tier).
- Subagent tree status model ([subagents](subagents.md)).

Outputs:
- Ordered transcript items for the viewed conversation, with stripped clean text and retained Agent
  Effort tier metadata.
- At most one spawn line item per child (`rlmChildId`) in a parent conversation.

## 3. States and transitions

None.

## 4. Interactions and contracts

### Agent Effort line stripping and pending reconciliation

- Transcript projection strips one recognized leading `[agent-effort: <tier>]` line (LF or CRLF)
  from user messages and retains its tier as message metadata.
- Both pending bubbles and transcript bubbles hide that one leading line.
- Pending bubbles reconcile against the stripped clean text and the wire tier.
- Unknown tags and tags appearing later in the message are left intact.

### Subagent spawn line sources

- A parent conversation includes one spawn line per child (`rlmChildId`), with no live duration.
- Live `rlm_child_update` session events add the spawn line at the end of the conversation (this
  event never appears in the attach snapshot).
- For finished children, the parent's `rlm_child_terminal_notice` message anchors the spawn line in
  the history.
- The spawn line's status comes from the subagent tree model (single source of truth;
  [subagents](subagents.md)).
- Visual format (`⑂ name · status · Open ›`) and click behaviour are owned by
  [ui/conversation/transcript.md](../ui/conversation/transcript.md).

## 5. Edge cases and invariants

- Only one recognized leading Agent Effort line is stripped; unrecognized tags and non-leading tags
  are never modified.
- Spawn lines never duplicate for the same `rlmChildId`.

## 6. Unshipped approved targets

None.

## 7. Related components

- [daemon-client](daemon-client.md) — supplies attach snapshots and live event streams.
- [sending](sending.md) — creates pending sends that reconcile here.
- [agent-effort](agent-effort.md) — defines valid `[agent-effort: <tier>]` wire lines.
- [subagents](subagents.md) — supplies the single-source status for spawn lines.
- [diagnostics](diagnostics.md) — compares turn latency against the unstripped wire echo.
- [ui/conversation/transcript.md](../ui/conversation/transcript.md) — renders projected items and spawn lines.
