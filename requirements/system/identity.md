# Identity and lifetime

Defines the identity keys for bot tabs and Sessions, how state behaves across rebirth, rename, and
provisional rekey, and the lifetime of every piece of per-row or per-session state.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `Ordering`, `Roster`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: list identity keys, bot rebirth and rename semantics, the cross-feature state identity
  and lifetime table, and strict Rebirth request identity proof (active roster identity plus a
  unique exact live root whose present canonical name is the captured Fleet name) with the
  durable-ID lifetime of a captured Rebirth confirmation, request, and error, and the alias
  lifetime around that proof (saved-row aliases and the captured live alias), and Continue attachment identity.
- Does not own: `state.json` serialization → [persistence](persistence.md); send-completion
  tracking and provisional-to-durable send rekey mechanics → [sending](sending.md); voice clip
  rekey → [voice](voice.md).

## 2. Model

### List keys

- **Bot rows (`Bots`, `Long Running`, `Cron`):** keyed by **bot name** (the FleetOS roster entry name).
- **Sessions list:** keyed by **durable root session ID**. Displaying a session in `B` (see [Sidebar](../ui/sidebar.md)) still uses its canonical Sessions identity for conversation, drafts, pending sends, wake, read state, and session controls. Switching tabs without changing the canonical selection does not reconnect the session.
- **Long Running bots in Bots:** a Long Running bot shown in `B` keeps its canonical Long Running identity (bot name under the Long Running list) for conversation, drafts, pending sends, wake, and read state, like a projected session. Switching between those presentations without changing the canonical selection does not reconnect the session.

### Identity and lifetime table

| State or work | Owner / identity | Lifetime |
|---|---|---|
| Bot pin, saved manual order, and selected row | Fleet roster name | Persist across rebirth; follow a verified rename. |
| Long Running Bots membership | Roster name, with last confirmed durable ID | Follows uniquely matching roster name and session lineage on rename or rebirth. An old alias or reused name alone does not transfer an opt-in. |
| Plain-session pin, saved manual order, selections, Bots membership, and archive | Durable root session ID | Persist for the same session. |
| Main composer draft | Sidebar row | In memory only while the app runs; a row-keyed draft is not a guarantee of session-scoped delivery. The draft's editor identity (what the IME deferral keys on, [ui/composer.md](../ui/composer.md)) is rekeyed with the draft, so a row rekey is not a draft switch. |
| Pending send and wake completion | Original session identity | Rekey only when the roster confirms the same session; never complete against a replacement. An in-flight standalone wake clears its waking state under the new row key after a bot rename or provisional rekey. |
| Voice clips and transcription | Original durable session ID | Persist clips and follow proven provisional rekeys; no automatic move to a reborn session. |
| [Guarded-send token](sending.md#sending-from-a-saved-transcript) | Original durable ID, then one verified live worker and attachment generation | Single-use and in memory only. Returning to a previously selected root does not revive it. |
| [Saved transcript](transcript-cache.md) | Durable root session ID | In memory for this launch only. Never transferred on rebirth. |
| Continue evidence, claim and action status | Verified root attachment (durable, live, worker, cursor and local attachment identity) | In memory only for that attachment. Never transferred to a successor. |
| Side thread and draft | Sidebar row plus session identity | Run-time only; no cross-rebirth reuse. |

## 3. States and transitions

| Event | Trigger | Effect |
|---|---|---|
| Bot rebirth | Roster keeps the same bot name with a new `sessionId` | Bot keeps its sidebar row identity, pin, saved manual slot, and any opt-in to show it in Bots as a Long Running row. Its displayed position follows [Sidebar](../ui/sidebar.md). The conversation pane switches to the new session; session-scoped work (pending sends, wake completion, side thread, voice clips) does not carry over to the replacement. |
| Bot rename | Roster entry lists `previousNames` | Persisted records under an old name move to the new name across all bot tabs (`Bots`, `Long Running`, `Cron`). A Long Running opt-in follows the matching roster lineage described above. The in-memory composer draft and its editor identity follow the row. |
| Bot tab reclassification | Roster labels change at runtime, moving an active bot across `Bots`, `Long Running`, and `Cron` | The in-memory composer draft and its editor identity follow the bot row; active session-scoped runtime work (in-flight sends, pending bubbles, send/wake state, active voice/side-question targets, unread state) follows only when `sessionId` matches (preserving rebirth isolation); persisted per-tab records stay independent per tab. A move between `Bots` and `Long Running` keeps the bot selected in `Bots` only if the same bot remains visible there under the [sidebar membership rules](../ui/sidebar.md#5-edge-cases-and-invariants). Otherwise, use the normal first-visible-row fallback (or no selection when empty). In `Long Running`, a bot leaving the tab also triggers the normal fallback when selected. A bot that remains selected reattaches once because the canonical list changed. |
| Bot retirement | Roster marks bot retired | Persisted records of retired bots are kept (not deleted). |
| Continue attachment boundary | Detach, reconnect, rebind, rekey, store or worker change, reopen, replacement, retirement, archive, or effective root/child navigation | Discard the existing evidence and any undispatched claim. Returning to the same row does not revive either. |
| Provisional rekey | Roster confirms a newly created Sessions row under its durable session ID (or replaces a live-only row with a single durable row for the same live worker) | In-flight sends ([sending](sending.md)) and voice clip metadata ([voice](voice.md)) move to the confirmed durable ID; the composer draft and its editor identity follow the row. |

## 4. Interactions and contracts

- Bot identity is its name; switching sidebar lists preserves each list's own selection, pins,
  manual pinned order, and send times ([persistence](persistence.md)).
- Main composer per-row drafts are kept in memory while the app runs ([ui/composer.md](../ui/composer.md)).

### Continue attachment identity

- A Continue attachment pins the verified durable and active session IDs, worker instance ID, local attachment identity, and raw attach cursor watermark and generation. Only an explicit root route with consistent route metadata and valid increasing cursors in that generation can supply evidence after the watermark. Selection names and inferred IDs are not proof.
- Identity follows the canonical root while the attachment is unchanged. Merely presenting a Sessions alias in Bots or moving the same root between tabs cannot create a new action. Both live and durable axes must match when revalidating; ambiguities fail closed. A Continue-only binding failure discards the action's proof, without itself reattaching or resetting the ordinary transcript. [Sending](sending/continue.md) owns admission and outcomes.

### Rebirth request identity

- A Rebirth request targets only a selected active bot with exactly one active roster entry for
  the bot name and durable ID and exactly one live daemon root whose durable and live IDs both
  match exactly and whose present canonical `sessionName` is exactly the captured Fleet name.
  Its nonblank `workerInstanceId` must match the attached summary and both raw lists. A verified
  successor instance invalidates the old attachment and retires predecessor-only observations,
  even when the durable and live IDs did not change. The list request must have started after
  the attachment or work observation it replaces. Admission still requires fresh attached
  and raw-list proof of the successor; a process change does not prove what happened to queued work.
  Identity is checked from the raw roster and daemon-list evidence before either the roster or
  the list projection is built; a permissive decoder's defaults for a missing `activeSessionId`
  or depth are never identity evidence.
- Rejected: blank or missing IDs; alias, name, or path-only matches; a candidate whose present
  canonical `sessionName` is missing, non-canonical, or differs from the captured Fleet name (a
  rename that landed before the roster published the name vetoes); duplicate or conflicting rows
  under either the live or the durable ID (including a colliding child); absent or malformed root
  proof; child markers (`rlmChildId`, `parentActiveSessionId`, `parentSessionId`); and a plain
  session projected into a bot tab. A separate saved row for the same durable session is an alias,
  never another live candidate: it neither blocks nor extends the proof and is no longer tolerated
  once its IDs collide with the live candidate. The displayed tab never implies bot status. Malformed or
  ambiguous proof fails closed: no request is made ([sending](sending.md)).
- A [created-root lineage row](roster.md#session-identity-in-the-projection) — a depth-0 root whose
  only lineage field is a `parentSessionPath` — is valid root proof, so a reborn row can certify as
  an idle root.
- The staged confirmation and any request not yet handed to the writer are valid only for the
  original selection and attachment generation. Changing selection or replacing or losing that
  attachment invalidates them; returning to the same row does not revive them. A cursor-accepted
  attached `session_info_changed` invalidates a staged, undispatched confirmation the same way.
  A `session_binding` naming the previous attached live ID, or an attached-session replace,
  resync, attach or detach notice, also invalidates the attachment proof itself. New eligibility
  needs a verified attachment and later exact list; neither can revive the invalidated token.
- A handed-off request and its status stay with the original durable ID across relabels,
  renames and tab moves and never transfer to a same-name replacement (see §3). A roster
  transition releases the durable guard only on authoritative removal or replacement, not a
  rename alone. [Sending](sending.md) owns the other outcomes that release the guard.

## 5. Edge cases and invariants

- Continue results belong to the original attachment only, not to another selection or a row that reuses its name.
- Records of retired bots are kept so reinstatement or history preserves prior metadata.
- Completion of session-scoped operations (sends, wakes, Rebirth requests) is never applied to a
  reborn replacement that happens to reuse the same bot row key.

## 6. Unshipped approved targets

None.

## 7. Related components

- [persistence](persistence.md) — persists bot-keyed and session-keyed records in `state.json`.
- [sending](sending.md) — enforces session-identity guards on pending sends and provisional rekeys.
- [voice](voice.md) — owns durable-session-ID clip storage and provisional rekey.
- [side-questions](side-questions.md) — enforces run-time-only, no-cross-rebirth thread lifetime.
- [ui/status-line.md](../ui/status-line.md) — Rebirth item visibility that consumes this proof.
