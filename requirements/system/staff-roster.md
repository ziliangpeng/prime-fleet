# Staff roster

Reads the optional staff roster `staff.json` and builds the reporting tree shown in the sidebar's
Staff section.

| | |
|---|---|
| Parent | [system](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `StaffTree`, `Roster`, `Ordering` |

## 1. Purpose and boundaries

- Owns: the `staff.json` schema and failure rule, which bots are staff, and the tree and its order.
- Does not own: session ID, status, and labels of a staff bot → [Roster](roster.md); placement of the
  Staff section → [Sidebar](../ui/sidebar.md); row indentation, tooltip, and accessibility text →
  [Rows](../ui/sidebar/rows.md); the local fallback list → [Persistence](persistence.md#local-app-preferences).

## 2. Model

`<agent dir>/fleet/staff.json`, next to `fleet.json`:

```json
{
  "version": 1,
  "staff": [
    { "name": "staff-alpha", "title": "Coordinator", "reportsTo": null },
    { "name": "staff-beta", "title": "Activity radar", "reportsTo": "staff-alpha" }
  ]
}
```

| Field | Type | Rule |
|---|---|---|
| `version` | integer, required | `1`. Any other value makes the file unreadable. |
| `staff` | array, required | Array order is the display order among reports of the same manager. |
| `staff[].name` | string, required, unique | Exact, case-sensitive `name` of a bot in `fleet.json`. |
| `staff[].reportsTo` | string or `null`, required | The manager's `name`; `null` is the top level. |
| `staff[].title` | string, optional | Job title. |
| `staff[].badge` | string, optional | Text for the [staff row badge](../ui/sidebar/rows.md#2-model). Missing, empty, and non-string values are ignored. |

Unknown fields are ignored. An entry without a usable name is skipped, the first of two entries with
the same name wins, and a missing or non-string `reportsTo` counts as `null`.

## 3. States and transitions

| File state | Behaviour |
|---|---|
| Missing | No staff roster. The Staff section uses the [local fixed-bot preference](persistence.md#local-app-preferences), and is absent when that is empty. |
| Readable | The file alone decides the Staff section; the local preference is ignored, even when `staff` is empty. |
| Unreadable (permissions, invalid JSON, wrong `version`, no `staff` array) | Keep the last good staff roster and show `staff.json unreadable` with Retry. With no last good roster, act as if the file were missing. Bot and session rows stay fresh, and this is not a [roster failure](roster.md#5-edge-cases-and-invariants). |

## 4. Interactions and contracts

- The file is read on every successful roster refresh ([cadence](roster.md#refresh-cadence)); while `fleet.json` or the daemon list fails, the last good tree is kept. The app never writes it.
- An active bot named in the staff roster belongs to Bots (`B`), whatever its labels.

## 5. Edge cases and invariants

- **No row:** a staff entry whose bot is not active in `fleet.json` has no row. Its direct reports move
  to the top level.
- **Unknown manager:** the entry is at the top level.
- **Reporting loop:** every entry on the loop is at the top level. Entries that report to one of them
  from outside the loop stay under their manager.
- **Nothing disappears:** every staff entry with an active bot has exactly one row.
- **Any depth:** the tree has no depth limit.
- **Renames:** `previousNames` is not applied to `staff.json`; the file must use current names.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Roster](roster.md) — `fleet.json`, bot classification, and refresh cadence.
- [Sidebar](../ui/sidebar.md) — Staff section and ordering.
- [Rows](../ui/sidebar/rows.md) — staff row indentation and text.
