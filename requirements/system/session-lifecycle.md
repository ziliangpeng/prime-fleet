# Session lifecycle

Zero-token lifecycle operations for creating plain sessions, retiring and reinstating bots, and archiving and restoring sessions.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `SessionCreator`, `SessionKiller`, `FleetStore`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: new plain session creation, bot retirement and reinstatement (including the one roster write to `fleet.json`), session archiving and restoration, and lifecycle safety invariants.
- Does not own: the "+" button, quick-create triggers, and new-session sheet UI → [New session](../ui/sidebar/new-session.md).
- Does not own: sidebar row action buttons, confirmation dialogs, Undo banner UI, and recovery footers → [Lifecycle actions](../ui/sidebar/lifecycle-actions.md).
- Does not own: provisional-to-durable row rekeying rules → [Identity](identity.md).
- Does not own: `archivedSessionKeys` schema → [Persistence](persistence.md).
- Does not own: voice clip retention → [Voice](voice.md).
- Does not own: rebirth requests → [Sending](sending.md).

## 2. Model

Lifecycle operations act on two stores and the daemon without consuming LLM tokens:

| Store / actor | Role in lifecycle |
|---|---|
| Daemon (`create`, `kill`) | Creates new plain sessions and stops live workers on retire or archive. |
| `fleet.json` (via `FleetStore`) | Stores bot `status` (`"active"` / `"retired"`) and `retired` ISO 8601 timestamp. The only roster write the app performs. |
| `state.json` (`archivedSessionKeys`) | Records archived plain-session keys (newest first) to hide them from active lists ([Persistence](persistence.md)). |

## 3. States and transitions

| Operation | Precondition | Effect | Reversible by |
|---|---|---|---|
| Create session | Daemon reachable; no other create in flight | Sends daemon `create` without `sessionPath`; triggers immediate roster refresh (inserts a provisional row if the roster lags); selects and attaches the new row and focuses the composer | Archive session |
| Retire bot | User confirms retirement | Attempts to stop the verified bot worker; atomically writes `status = "retired"` and ISO 8601 `retired` timestamp to `fleet.json`; refreshes roster | Reinstate bot |
| Reinstate bot | Bot is in retired list | Atomically writes `status = "active"` and removes `retired` in `fleet.json`; refreshes roster | Retire bot |
| Archive session | Session is in Sessions list | Sends best-effort daemon `kill` for any live root worker; records the session key in `archivedSessionKeys` (newest first); hides row from active lists; starts a 5-second Undo window | Restore session or Undo banner |
| Restore / Archive Undo | Session key is in `archivedSessionKeys` | Removes the key from `archivedSessionKeys`, restoring list visibility | Archive session |

## 4. Interactions and contracts

### Creating a plain session

- Sends the daemon `create` command without a `sessionPath` (see [daemon protocol](../../docs/daemon-protocol.md)).
- On success, refreshes the roster immediately; if the roster lags, a provisional row stands in until confirmed ([Identity](identity.md)).
- Selects and attaches the new session and focuses the composer; the user types the first message as usual ([Sending](sending.md)); the session starts with the daemon's default thinking level.

### Retiring and reinstating a bot

- Confirmation claims the original bot's durable session ID before the dialog closes. A second
  Retire for that ID cannot compete. The claim lasts through the kill, roster write and refresh.
  A Rebirth already handed to the writer blocks Retire until the [Sending](sending.md) guard is
  released.
- Retire requests a fresh daemon list and checks that the original name and durable ID still
  identify one active Fleet roster entry before attempting a stop. It never uses the sidebar or
  last good list as proof. A stop requires an exact durable-ID match to a root, a ready live
  worker (including a live draft), and an explicit live ID with no conflicting live or durable
  aliases. A [lineage-bearing root](roster.md#session-identity-in-the-projection) can prove either
  the exact live worker to stop or that the session is already offline. A recovering placeholder
  cannot provide proof but blocks a stop if its worker ID collides with either target ID. A
  verified offline root needs no stop. Missing or conflicting proof skips `kill`. A definitive
  already-stopped reply for the target needs no further stop; an unknown result is unverified.
- If the stop cannot be verified, the roster edit can still succeed. The app distinguishes a
  saved retirement from an unverified worker stop (see [Lifecycle actions](../ui/sidebar/lifecycle-actions.md)).
  The roster mutation checks the same Fleet identity again; a removed, ambiguous, or replaced
  entry is left untouched. These checks are not a transaction with an external roster writer or
  the daemon.
- The app never writes session files; all session changes go through the daemon ([Invariants](../invariants.md)). The one roster write is Retire / Reinstate: an atomic `fleet.json` edit that preserves unknown keys and touches only `status` and `retired` of the named bot:
  - Retire sets `status = "retired"` and `retired` to an ISO 8601 timestamp.
  - Reinstate sets `status = "active"` and removes `retired`. It resolves the target row by
    durable session ID among retired rows; a removed, ambiguous, or replaced entry is left untouched.
- The writer stages the roster and its separate `fleet.json.prev` backup in the same directory as
  the live roster. At creation, both stages have at most owner read/write mode bits (`0600`) and
  do not inherit an access control list (ACL). The writer reads the live roster's bytes and access
  settings from the same open file. Before replacement, it applies the owner, group,
  read/write/execute bits, and extended ACL together. An existing backup keeps its own settings;
  a new backup uses the settings of the roster snapshot. The writer rejects a roster or backup
  that is a symlink or other non-regular file. This does not copy unrelated file metadata.
- The writer reads back the encoded roster bytes and calls `fsync` on the staged roster file.
  It saves the original snapshot as `fleet.json.prev`, then atomically renames the synced file
  over `fleet.json` without first unlinking or moving the original. The staged backup file is
  `fsync`ed before its rename as well, which greatly reduces the risk that a power loss loses
  the pre-edit snapshot. If staging, verification,
  permission handling, sync, backup, or replacement fails, the writer reports an error and leaves
  the original `fleet.json` readable at its normal path. The backup is not the live roster.
  This sync does not cover the directory entry or guarantee survival of sudden power loss.
- Both actions refresh the roster on completion.

### Archiving and restoring a session

- Before attempting to stop the worker, Archive claims the known durable session ID and the
  exact live worker ID, when present. The claims last through persistence and roster refresh.
  Another Archive for the same session or worker is ignored. See [Sending](sending.md#rebirth-requests)
  for how Rebirth admission uses these claims.
- Archive stops any live root worker with daemon `kill` (best-effort: an already-stopped worker is not an error), appends/records the session key in `archivedSessionKeys` (newest first), hides the row from active lists, and exposes a 5-second Undo window ([Lifecycle actions](../ui/sidebar/lifecycle-actions.md)).
- Restore and Undo remove the key from `archivedSessionKeys`.

## 5. Edge cases and invariants

- **Zero-token operations**: create, retire, reinstate, archive, restore, and undo never send a prompt or consume model tokens.
- **No deletion**: retiring a bot or archiving a session never deletes session files, bot files, or transcripts. Voice clip retention is managed separately ([Voice](voice.md)).
- **Visibility-only recovery**: Reinstate, Restore, and Archive Undo restore list visibility only; they do not restart stopped workers or recover discarded pending UI state.
- **Plain session boundary**: a newly created session is a normal non-bot session and is never added to `fleet.json`.
- **Rebirth boundary**: the [Rebirth request](sending.md#rebirth-requests) does not perform the
  bot's lifecycle operations. Prime Fleet does not create, rename or stop a session for Rebirth,
  nor edit bot state, pointers, session files or the roster to perform it.
- **Best-effort `kill`**: an already-stopped worker during retire or archive is never treated as an error.

## 6. Unshipped approved targets

**Target T5a (not shipped).** When archiving a session whose root or any descendant is currently working, require user confirmation before stopping work or changing list state. An idle session continues to archive immediately. Dialog wording lives in [Lifecycle actions](../ui/sidebar/lifecycle-actions.md). Listed in [targets](../targets.md).

## 7. Related components

- [Transcript cache](transcript-cache.md) — removal and lifetime of in-memory copies.

- [New session](../ui/sidebar/new-session.md) — UI triggers, options sheet, in-flight guard, and inline error display.
- [Lifecycle actions](../ui/sidebar/lifecycle-actions.md) — row action buttons, retire dialog, Undo banner, and recovery footers.
- [Identity](identity.md) — provisional-to-durable rekeying for newly created sessions.
- [Persistence](persistence.md) — `archivedSessionKeys` storage in `state.json`.
- [Invariants](../invariants.md) — session-file non-mutation invariant.
- [Sending](sending.md) — the user-prompt rebirth request path (not an app-owned lifecycle operation).
