# Transcript cache

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `TranscriptCache`, `FleetViewModel` |

## 1. Purpose and boundaries

A repeat selection can show the last verified root transcript while a fresh attach runs.
No disk storage, background refresh of unselected sessions, live event updates, children,
side questions, or demo mode. The first visit after launch still attaches normally.

## 2. Model

A durable session ID indexes the model as loaded from a proven full snapshot, together with
its live ID, worker ID, event generation and sequence. No durable ID means no entry. The
cache keeps at most 16 entries, 32 MiB of projected item text overall and 8 MiB per entry.
Reading an entry updates its use order; least recently used entries leave first. These are text
limits, not total memory limits.

## 3. States and transitions

| Result for that durable ID | Effect on the entry |
|---|---|
| Accepted, proven and storable | Replace the copy |
| Accepted but empty, oversized or unproven | Remove the copy |
| Rejected by the saved-view attach rule | Remove the copy |
| Failed attach or stale result | Keep the copy |
| Successful local Archive or Retire | Remove the copy |
| Successful roster omits the ID from all visible rows | Remove the copy |

## 4. Interactions and contracts

When another root is selected, detach the previous root and publish a remembered copy, if any,
in the same turn before attaching or waiting for wake. Publish the copy and refresh results using
the [transcript replacement planner](conversation-model.md#transcript-replacement). The roster
supplies working state until the attach completes. [Conversation pane](../ui/conversation.md)
owns the indicators; [Daemon client](daemon-client.md) owns attach rejection.

## 5. Edge cases and invariants

A failed roster or missing worker is not removal. A former bot still visible in Sessions keeps
its entry unless locally retired. While local Archive or Retire is running the ID cannot be stored.
Rebirth uses a new durable ID. Removing a copy never deletes a transcript. To turn off the cache,
saved view and guarded sending, run `defaults write local.prime-fleet transcriptCacheEnabled -bool false`
and relaunch. Full reconnect behavior is unaffected.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Identity](identity.md) — copy lifetime and durable identity.
- [Sending](sending.md) — admission when the composer shows a saved copy.
- [Conversation pane](../ui/conversation.md) — saved-copy presentation and retry.
