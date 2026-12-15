# Persistence

Owns the `state.json` file format, top-level keys, defaults, version 1 migration, and atomic write
guarantees.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `Store`, `Ordering` |

## 1. Purpose and boundaries

- Owns: `state.json` schema, safe defaults for optional keys, version 1 → version 2 migration, and
  atomic file persistence.
- Does not own: `state.json` file path and `$PRIME_FLEET_STATE` override → [platform](platform.md);
  identity keys and rename migration semantics → [identity](identity.md); unread/seen semantics →
  [roster](roster.md); Effort keys' business rules → [agent-effort](agent-effort.md); voice config
  rules → [voice](voice.md); side-question layout rules → [side-questions](side-questions.md).

## 2. Model

Example version 2 document:

```json
{
  "version": 2,
  "bots": {
    "pinned": ["bot-alpha", "bot-beta"],
    "lastSentAt": { "bot-alpha": "2026-01-01T00:00:00Z" },
    "lastSeenAt": { "bot-beta": "2026-01-01T00:00:00Z" },
    "selected": "bot-alpha"
  },
  "sessions": {
    "pinned": ["session-42"],
    "lastSentAt": {},
    "lastSeenAt": {},
    "selected": "session-42"
  },
  "botsSessions": ["session-42"],
  "sidebarList": "bots",
  "sidebarVisible": true,
  "agentEffortBySession": { "session-42": "deep" }
}
```

### Key table

| Key | Type | Default | Owner |
|---|---|---|---|
| `version` | integer | `2` | This page |
| `bots` | object (`pinned`, `lastSentAt`, `lastSeenAt`, `selected`) | Empty lists/maps, `selected: null` | This page; pins and timestamps use bot names. `selected` is a bot name or the durable ID of a session shown in Bots ([identity](identity.md), [Sidebar](../ui/sidebar.md)). |
| `sessions` | object (`pinned`, `lastSentAt`, `lastSeenAt`, `selected`) | Empty lists/maps, `selected: null` | This page; keyed by durable session ID ([identity](identity.md)) |
| `longRunning` | object (`pinned`, `lastSentAt`, `lastSeenAt`, `selected`, optional) | Empty lists/maps, `selected: null` (omitted when empty) | This page; keyed by bot name ([identity](identity.md)) |
| `cron` | object (`pinned`, `lastSentAt`, `lastSeenAt`, `selected`, optional) | Empty lists/maps, `selected: null` (omitted when empty) | This page; keyed by bot name ([identity](identity.md)) |
| `botsSessions` | array of durable session IDs (optional) | `[]` (omitted when empty) | This page; [Sidebar](../ui/sidebar.md) owns membership rules |
| `sidebarList` | `"bots"` \| `"sessions"` \| `"longRunning"` \| `"cron"` | `"bots"` | This page ([ui/sidebar.md](../ui/sidebar.md)) |
| `sidebarVisible` | boolean | `true` | This page ([ui](../ui.md)) |
| `archivedSessionKeys` | array of durable session IDs | `[]` | This page; newest first ([session-lifecycle](session-lifecycle.md)) |
| `agentEffortBySession`, `agentEffortOrigins`, `pendingBalancedSessionIDs` | maps / arrays | Empty | [agent-effort](agent-effort.md) |
| `sideQuestionLayoutMode` | `"inline"` \| `"panel"` | `"inline"` | [ui/side-questions.md](../ui/side-questions.md) |
| `subagentPanelWidth` | number (optional) | Unset (default width in [ui/inspector.md](../ui/inspector.md)) | [ui/inspector.md](../ui/inspector.md) |
| `subagentPanelOpenedAt` | map (root key → ISO 8601 timestamp) | `{}` | [subagents](subagents.md) |
| `voiceClipsDirectory`, `voiceInput` | string / object | `voice-clips/` next to `state.json` / unset | [voice](voice.md) |
| `voiceClipsMaxCount` | integer (optional) | Unset (active in shipped code until Target T3 ships) | [voice](voice.md) |

## 3. States and transitions

| File state on load | Behaviour |
|---|---|
| Missing or corrupt `state.json` | Load empty default state; never crash. |
| Version 1 (flat top-level `pinned`, `lastSentAt`, `lastSeenAt`, `selected`) | Read into the `bots` list without losing data; first save rewrites in the unified version 2 object form. |
| Version 2 with missing optional fields | Apply safe defaults so older files (such as pre-Sessions files) continue to work. |

## 4. Interactions and contracts

- All four sidebar tabs (`bots`, `sessions`, `longRunning`, `cron`) use the same object structure (`pinned`, `lastSentAt`,
  `lastSeenAt`, `selected`).
- Pins, manual pinned order, send times, `sidebarList`, and `sidebarVisible` persist across app
  restarts.
- `archivedSessionKeys` stores archived roots by durable identity, newest first.

## 5. Edge cases and invariants

- All writes to `state.json` are atomic.
- A missing or corrupt `state.json` degrades to empty state without crashing.
- Optional fields always have safe defaults.

## 6. Unshipped approved targets

None.

## 7. Related components

- [platform](platform.md) — defines the `state.json` path and `$PRIME_FLEET_STATE`.
- [identity](identity.md) — owns bot-name and session-ID keys and `previousNames` migration.
- [roster](roster.md) — consumes `archivedSessionKeys` and owns Target T2 seen semantics.
- [agent-effort](agent-effort.md) — owns Effort persistence keys.
- [voice](voice.md) — owns `voiceClipsDirectory`, `voiceInput`, and Target T3 clip retention.
