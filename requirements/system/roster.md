# Roster

Projects the sidebar bot tabs (Bots, Long Running, Cron) and Sessions list from `fleet.json` and the daemon session list, including row
liveness, working state, activity timestamps, labels, and unread state.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `Roster`, `FleetFile` |

## 1. Purpose and boundaries

- Owns: canonical bot and session classification (Bots, Long Running, Cron, Sessions), `fleet.json` label vocabulary and bot label fields,
  online/working/last-activity projection, `cwd` propagation, session display-name fallback data,
  unread/seen state rules, refresh cadence, and daemon-error fallback.
- Does not own: sidebar ordering, header layout, and `daemon unreachable` placement →
  [ui/sidebar.md](../ui/sidebar.md); row visual rendering, tints, and pills →
  [ui/sidebar/rows.md](../ui/sidebar/rows.md); identity keys, rebirth, and rename →
  [identity](identity.md); archive persistence → [persistence](persistence.md); Retire / Reinstate
  roster writes → [session lifecycle](session-lifecycle.md#retiring-and-reinstating-a-bot).

## 2. Model

Inputs:
- Fleet roster file `<agent dir>/fleet/fleet.json` ([platform](platform.md)). The daemon does not
  know about bots; bots exist only in the FleetOS roster layer.
- Daemon session list (same data as `prime-agent list --all --json`, including saved and draft
  sessions).

Projected row fields:

| Field | Source | Notes |
|---|---|---|
| Membership | `fleet.json` + daemon list | Active `fleet.json` bots (`status == "active"`) split by explicit label IDs: Cron (`cron`, takes precedence over `long-running`), Long Running (`long-running` without `cron`), Bots (neither). Staff always stay in Bots whatever their labels ([staff-roster.md](staff-roster.md)). Sessions = non-archived root sessions (`rlmDepth` 0) excluding all active `fleet.json` entries. Subagents are never shown. |
| Online | Daemon list `workerState` | Online when the daemon reports a live worker (`workerState` present). |
| Working | Daemon list + subagent tree | True while the root or any subagent is running. |
| Last activity (offline bot) | Daemon list → file `stat` | Use `lastActivityAt` first, then `modified` if `lastActivityAt` is missing or invalid; only if neither is usable, `stat` the session file for `mtime`. Never read session-file contents. |
| `cwd` | Daemon list (optional) | Used to resolve relative Markdown image paths against the viewed root or subagent's own directory ([ui/conversation/markdown-and-media.md](../ui/conversation/markdown-and-media.md)). Never guessed; never read from a session file; no extra daemon request. |
| Thinking level | Daemon `list` row `thinkingLevel` (optional string) | Reported independently of `model` and `workerState`. Used by [Subagents](subagents.md#tree-construction). |
| Session display name | Daemon `sessionName` | Unnamed sessions fall back to the first characters of their first message (single line, truncated). A first line that is a retired effort-feature tag (`[agent-effort: interactive/balanced/deep]`, ignoring surrounding whitespace) is skipped and the next non-empty line is used; a message containing only the tag keeps it. |
| Bot labels | `fleet.json` | Ordered by the bot's `labels` array. Optional top-level `labels` vocabulary maps IDs to `displayName`, `color`, and optional `description`. Allowed colors: `blue`, `amber`, `green`, `purple`, `gray`, `red`; missing or unknown color uses `gray`; missing `displayName` uses the ID. Read-only; session rows have none. |

## 3. States and transitions

| Row activity state | Entered when | Leaves when |
|---|---|---|
| Offline | Daemon reports no live worker (`workerState` absent) | Daemon reports a live worker |
| Online idle | Live worker reported and neither root nor any subagent is running | Work starts or worker stops |
| Working | Root or any subagent is running | All work stops |

Unread state (shipped):
- A row tracks whether it has unread activity; selecting the row clears unread.
- Working takes precedence over unread in row presentation ([ui/sidebar/rows.md](../ui/sidebar/rows.md)).
- Target unread and seen semantics are defined in Section 6 (Target T2).

## 4. Interactions and contracts

### Classification

Active entries of `~/.prime/agent/fleet/fleet.json` (`status == "active"`) are partitioned into three
disjoint bot groups. Bots in the [staff roster](staff-roster.md) are always in Bots. The others use
explicit `labels` IDs only (the app never adds or modifies labels):

- **Cron (`C`):** active bots whose `labels` array includes `"cron"`. When a bot carries both
  `"cron"` and `"long-running"`, Cron takes precedence so the bot appears only in Cron with no
  duplicates.
- **Long Running (`L`):** active bots whose `labels` array includes `"long-running"` and does not
  include `"cron"`.
- **Bots (`B`):** staff, and active bots with neither `"cron"` nor `"long-running"`. This roster group excludes
  ordinary sessions and retired bots.
- **Sessions (`S`, shipped):** root sessions (`rlmDepth` 0) from the daemon session
  list excluding all active `fleet.json` entries (across Bots, Long Running, and Cron) and archived
  sessions (`archivedSessionKeys` in [persistence](persistence.md)). Ordinary drafts and live/saved
  roots are shown; subagents are never shown. The [Sidebar](../ui/sidebar.md) owns any extra display of a Sessions row in Bots and of a Long Running bot in Bots; neither changes roster classification.

### Session identity in the projection

- A bot takes daemon state from the root whose durable ID equals its Fleet session ID. A row
  with another durable ID cannot substitute even if its live ID equals the Fleet ID. For legacy
  rows without a durable ID, a matching live ID is a display fallback only when there is no
  exact durable match. An unambiguous live match takes precedence over a saved row for the same
  session; a live ID shared by multiple workers is not projected onto a bot.
- Sessions membership uses the daemon root's durable ID when present, otherwise its live ID.
  A different durable session stays in Sessions even if its live ID matches a bot's durable ID.
- A depth-0 root whose only lineage field is a `parentSessionPath` carries created-root lineage:
  the daemon records the path on roots created by another session (`rlm.create_session`), including
  every rebirth successor. It is an ordinary root for bot projection, Sessions membership, and root
  proof; the path is lineage metadata, never a parent link, so the root never counts as a descendant
  of its creator. `rlmChildId`, `parentActiveSessionId`, or `parentSessionId` on a row are child
  markers that disqualify root proof.

### Refresh cadence

- Re-read the roster every `3 s` while the app is active and every `15 s` otherwise.
- New bots appear and retired bots disappear without restarting the app.

## 5. Edge cases and invariants

- **Request ordering:** roster requests are ordered at start so a delayed result or fallback cannot
  replace newer rows.
- **Fleet file missing or unreadable:** try to read `fleet.json` directly. Only Cocoa's
  file-read-no-such-file result means the file is missing; in that case, use an empty fleet
  roster and still list daemon sessions. If a parent directory cannot be traversed, a
  permission error (Cocoa 257) can occur even though the old existence check said the file
  was absent. Report `fleet.json unreadable`, skip the daemon list for that refresh, and
  keep the last good sidebar rows. Invalid JSON or a missing `bots` array still produces
  the same unreadable result as before.
- **Daemon failure:** on daemon errors, keep the last good roster and report `daemon unreachable`
  (displayed in [ui/sidebar.md](../ui/sidebar.md)).
- **No session-file content reads:** fallback `mtime` lookup uses `stat` only; unknown `cwd` never
  triggers a session-file read or guess ([invariants](../invariants.md)).

## 6. Unshipped approved targets

- **Target T2 (not shipped).** Mark a row unread only for a completed turn with an assistant reply
  the user has not viewed; tool, heartbeat, and general activity timestamps alone must not mark it
  unread. Mark a reply seen only when that conversation is displayed while the app is in the
  foreground — a row selected behind another app is not enough. Listed in
  [targets](../targets.md).
- **Target T5b (not shipped).** Project ordinary Sessions and bot history separately. Classify
  roots (`rlmDepth` 0) by durable session ID using the roster's current and recorded previous
  session identities, excluding current bot roots, retired bot roots, and superseded bot roots from
  ordinary Sessions. Never infer historical membership from a display-name match. Archive remains a
  separate persistent state keyed by session ID. Standalone bot-history UI lives in
  [ui/sidebar/lifecycle-actions.md](../ui/sidebar/lifecycle-actions.md). Listed in
  [targets](../targets.md).

## 7. Related components

- [ui/sidebar.md](../ui/sidebar.md) — renders the B/S/L/C tabs, per-tab counts, ordering, and `daemon unreachable`.
- [ui/sidebar/rows.md](../ui/sidebar/rows.md) — renders row status indicators, tints, unread dot, and label pills.
- [identity](identity.md) — owns list keys, rebirth, and rename.
- [persistence](persistence.md) — persists `archivedSessionKeys` and `lastSeenAt`.
- [ui/conversation/markdown-and-media.md](../ui/conversation/markdown-and-media.md) — consumes `cwd` for relative image paths.
