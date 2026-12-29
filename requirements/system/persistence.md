# Persistence

Owns the `state.json` file format, top-level keys, defaults, version 1 migration, corrupt-file
recovery, and atomic write guarantees. Also defines the local fixed-bot preference.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `Store`, `Ordering`; `PrimeFleet`: `AppRuntime` |

## 1. Purpose and boundaries

- Owns: `state.json` schema, safe defaults for optional keys, version 1 → version 2 migration,
  corrupt-file recovery, atomic file persistence, and the local fixed-bot preference.
- Does not own: `state.json` file path and `$PRIME_FLEET_STATE` override → [platform](platform.md);
  identity keys and rename migration semantics → [identity](identity.md); unread/seen semantics →
  [roster](roster.md); voice config
  rules → [voice](voice.md); side-question layout rules → [side-questions](side-questions.md);
  pinned ordering and lock interactions → [Sidebar](../ui/sidebar.md).

## 2. Model

Example version 2 document:

```json
{
  "version": 2,
  "bots": {
    "pinned": ["bot-alpha", "bot-beta"],
    "lastSentAt": { "bot-alpha": "2026-01-01T00:00:00Z" },
    "lastSeenAt": { "bot-beta": "2026-01-01T00:00:00Z" },
    "selected": "bot-alpha",
    "pinnedOrderLocked": false
  },
  "sessions": {
    "pinned": ["session-42"],
    "lastSentAt": {},
    "lastSeenAt": {},
    "selected": "session-42"
  },
  "botsSessions": ["session-42"],
  "botsLongRunning": {"bot-worker": "session-worker"},
  "sidebarList": "bots",
  "sidebarVisible": true
}
```

### Key table

| Key | Type | Default | Owner |
|---|---|---|---|
| `version` | integer | `2` | This page |
| `bots` | [Tab object](#tab-object) | Empty lists/maps, `selected: null` | This page; pins and timestamps use bot names. `selected` is a bot name (a plain or a Long Running bot shown in Bots), or the durable ID of a session shown in Bots ([identity](identity.md), [Sidebar](../ui/sidebar.md)). |
| `sessions` | [Tab object](#tab-object) | Empty lists/maps, `selected: null` | This page; keyed by durable session ID ([identity](identity.md)) |
| `longRunning` | [Tab object](#tab-object) (optional) | Empty lists/maps, `selected: null` | This page; keyed by bot name ([identity](identity.md)) |
| `cron` | [Tab object](#tab-object) (optional) | Empty lists/maps, `selected: null` | This page; keyed by bot name ([identity](identity.md)) |
| `botsSessions` | array of durable session IDs (optional) | `[]` (omitted when empty) | This page; [Sidebar](../ui/sidebar.md) owns membership rules |
| `botsLongRunning` | object from opted-in roster name to last confirmed durable ID (optional) | `{}` if absent, null, or malformed (omitted when empty) | This page; [Sidebar](../ui/sidebar.md) owns membership rules and [Identity](identity.md) owns migration |
| `sidebarList` | `"bots"` \| `"sessions"` \| `"longRunning"` \| `"cron"` | `"bots"` | This page ([ui/sidebar.md](../ui/sidebar.md)) |
| `sidebarVisible` | boolean | `true` | This page ([ui](../ui.md)) |
| `archivedSessionKeys` | array of durable session IDs | `[]` | This page; newest first ([session-lifecycle](session-lifecycle.md)) |
| `sideQuestionLayoutMode` | `"inline"` \| `"panel"` | `"inline"` | [ui/side-questions.md](../ui/side-questions.md) |
| `subagentPanelWidth` | number (optional) | Unset (default width in [ui/inspector.md](../ui/inspector.md)) | [ui/inspector.md](../ui/inspector.md) |
| `subagentSeenFailedChildren` | map (root key → array of seen failed-descendant session ids), omitted when empty | `{}` | [subagents](subagents.md) |
| `voiceClipsDirectory`, `voiceInput` | string / object | `voice-clips/` next to `state.json` / unset | [voice](voice.md) |
| `voiceClipsMaxCount` | integer (optional) | Unset (active in shipped code until Target T3 ships) | [voice](voice.md) |

### Tab object

Each tab object contains `pinned`, `lastSentAt`, `lastSeenAt`, optional `selected`, and this shared optional key:

| Key | Type | Default | Encoding |
|---|---|---|---|
| `pinnedOrderLocked` | boolean (optional, nested in the tab only) | `true` (locked) when absent, `null`, or the wrong type | Write `false` for unlocked; omit when locked. |

Omit `longRunning` and `cron` when all their fields are at their defaults. An unlocked tab is nondefault and its object is written even when it has no pins, timestamps, or selection. `bots` and `sessions` are written even at defaults. The lock key does not change other tab fields' types or encoding.

### Local app preferences

`fixedBotNames` is an ordered array of exact, case-sensitive current roster names in the app's
`UserDefaults` domain (see [Platform](platform.md)). Production reads it once at launch; it is not
part of `state.json`. A missing or incorrectly typed value is empty. Empty names are ignored, and
repeated names use their first position. The app does not write or migrate the preference, including
after a roster rename. It is used only while there is no [staff roster](staff-roster.md). [Sidebar](../ui/sidebar.md) owns which rows are displayed.

## 3. States and transitions

| File state on load | Behaviour |
|---|---|
| Missing `state.json` | Load empty default state without making a backup or showing an error. |
| `state.json` is readable but corrupt: it has a version below 1, or cannot be decoded as app state and is not recognized as a newer schema | Back up the original bytes in a sibling file and load empty default state. Show a dismissible error once per distinct outcome per app run. The error identifies the backup, or says the original is still in place if the backup failed. |
| Opening or reading `state.json` still fails after the [retry](#5-edge-cases-and-invariants) for a reason other than absence, or its final path component is a symbolic link or another non-regular file | Load empty default state and use the same backup-failure alert. Do not treat these cases as a missing file. |
| Version 1 (flat top-level `pinned`, `lastSentAt`, `lastSeenAt`, `selected`) | Read into the `bots` list without losing data and use the [tab default](#tab-object) for its lock mode; the usual first save rewrites in the unified version 2 object form. |
| Version 2 with missing optional fields | Apply safe defaults. Older version 2 files, including files without `longRunning` or `cron`, keep their existing state and use the [tab default](#tab-object) wherever the lock key is absent. No migration write is needed just to add the lock mode. |

Rollback is supported to the immediately preceding version 2 schema: the four-tab schema that understands all existing fields except the lock mode.

| Rollback action | Behaviour |
|---|---|
| Older build reads the file | Ignores the extra nested key and shows the saved manual order. Reading alone does not remove the key. |
| Older build saves the file | Drops the lock key, including on an automatic selection or seen-state save. On re-upgrade, the mode uses the [tab default](#tab-object); the older build's supported state remains usable. |

Earlier schemas are not covered even if they also use version 2. A Bots/Sessions-only reader may reject `longRunning` or `cron` as the active tab and load empty state. Its writer can drop the Long Running and Cron objects even when it accepts the active tab. The future-version backup does not protect saves between schemas with the same version number.

## 4. Interactions and contracts

- Pins, manual pinned order, the per-tab lock mode, send times, `sidebarList`, and `sidebarVisible` persist across app restarts.
- A mode change and any saved-order change it makes are written together in one atomic save via the existing `StateStore.save` path. [Sidebar](../ui/sidebar.md) owns the visible order and the interactions that commit it.
- `archivedSessionKeys` stores archived roots by durable identity, newest first.

## 5. Edge cases and invariants

- All writes to `state.json` are atomic.
- Activity-only changes to the displayed order add no state-file writes; existing writes for other state are unchanged.
- A save may replace corrupt state only after making a recovery backup or verifying an existing
  copy. A read or backup failure blocks the save without changing the original. A failed open or
  read, on load or save, is retried once immediately; only a second failure counts as a failed read.
  After a failed read, the store requires a backup before saving over that path even if the file
  becomes readable and valid, because the app may have loaded defaults. A successful read alone
  does not clear this requirement; verified absence or successful recovery does. If recovery
  reveals a newer version, move it to its versioned backup. An existing same-version backup is
  reused as the verified copy if it is a regular file with the live file's exact bytes and access
  settings; otherwise it is stale and is replaced when it can be removed, because the live file
  is the newest. An ordinary newer-version save also moves the file aside, always replacing a
  same-version backup when it can be removed. A failed move blocks the save on both paths
  and reports the same backup failure.
- A recovery copy keeps the source file's mode, owner, group, and extended ACL. During backup,
  staged bytes are not accessible to other users. The backup is published without overwriting
  an existing path. A same-digest copy is reused only if it is a regular file with the same
  bytes and access settings. If a conflicting path occupies that name (for example, an older
  backup with broader access), it is left untouched; move it to a safe location before retrying.
- Optional fields always have safe defaults.
- Removed keys (for example the retired per-session tier maps from the removed effort feature)
  are not in the reader's key set, so a state file that still carries them loads cleanly with
  those keys ignored, and the next save drops them.

## 6. Unshipped approved targets

None.

## 7. Related components

- [platform](platform.md) — defines the `state.json` path and `$PRIME_FLEET_STATE`.
- [identity](identity.md) — owns bot-name and session-ID keys and `previousNames` migration.
- [roster](roster.md) — consumes `archivedSessionKeys` and owns Target T2 seen semantics.
- [voice](voice.md) — owns `voiceClipsDirectory`, `voiceInput`, and Target T3 clip retention.
