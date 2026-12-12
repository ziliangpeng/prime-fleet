# Lifecycle actions

Sidebar UI for zero-token session and bot lifecycle actions: the row action button, Retire Bot dialog, Archive Session with Undo banner, and recovery footers.

| | |
|---|---|
| Parent | [Sidebar](../sidebar.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentSidebar`; `FleetCore`: `FleetViewModel`, `SessionKiller`, `FleetStore` |

## 1. Purpose and boundaries

- Owns: trailing `archivebox` row action button and tooltips, Retire Bot confirmation dialog, Archive Session immediate action and 5-second Undo banner, and collapsed `Retired (N)` / `Archived (N)` recovery footers with Reinstate / Restore buttons.
- Does not own: context menu entries (`Retire Bot…` / `Archive Session`) → [Rows](rows.md).
- Does not own: daemon `kill`, atomic `fleet.json` edits, and `archivedSessionKeys` persistence → [Session lifecycle](../../system/session-lifecycle.md), [Persistence](../../system/persistence.md).
- Does not own: voice clip retention rules → [Voice](../../system/voice.md).

## 2. Model

```
Row (hovered/selected):  ...  [archivebox]

Undo banner (5 s):       [ Session archived   [Undo] ]

Footer (Bots):           ▸ Retired (N)
                           bot-alpha          [Reinstate]

Footer (Sessions):       ▸ Archived (N)
                           session-title      [Restore]
```

- **Row action button**: compact trailing icon button using SF Symbol `archivebox`, hidden at rest and shown while the row is hovered or selected on every row of both lists. Tooltip is `Retire bot` in Bots and `Archive session` in Sessions.
- **Retire dialog** (Bots): confirmation dialog titled `Retire <name>?`, explaining that it stops any live worker, hides the bot from Bots, and keeps all files and history (0 tokens).
- **Undo banner** (Sessions): 5-second banner shown after archiving a session, with an **Undo** button.
- **Recovery footers**:
  - Bottom of **Bots**: collapsed `Retired (N)` disclosure row (shown when at least one retired bot exists) that expands to list retired bots, each with a **Reinstate** button.
  - Bottom of **Sessions**: collapsed `Archived (N)` disclosure row (shown when at least one archived session exists) that expands to list archived sessions, each with a **Restore** button.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Row action hidden | Row neither hovered nor selected | `archivebox` hidden | Row hovered or selected |
| Row action visible | Row hovered or selected | Shows `archivebox` with list-specific tooltip (`Retire bot` / `Archive session`) | Row unhovered and deselected |
| Retire confirmation | `Retire bot` button or `Retire Bot…` context menu item clicked | Shows `Retire <name>?` confirmation dialog | Confirmed (stops worker best-effort, saves retirement, refreshes roster, moves selection to another active bot or none if selected) or cancelled |
| Archived with Undo | `Archive session` button or `Archive Session` context menu item clicked on an idle session | Stops any live root worker (best-effort), hides row from active lists, shows 5-second **Undo** banner | 5 seconds elapse or **Undo** clicked (restores list visibility only) |
| Recovery footer collapsed | At least one retired bot (Bots) or archived session (Sessions) exists | Shows `Retired (N)` or `Archived (N)` disclosure row at bottom of list | User expands footer or count drops to 0 |
| Recovery footer expanded | User expands `Retired (N)` / `Archived (N)` | Lists retired bots with **Reinstate** or archived sessions with **Restore** | User collapses footer or last entry is reinstated/restored |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Confirm `Retire <name>?` | Bots list | Stops live worker (best-effort daemon `kill`), persists retirement ([Session lifecycle](../../system/session-lifecycle.md)), refreshes roster; if the retired bot was selected, moves selection to another active bot (or none) |
| Click `Archive session` / `Archive Session` | Sessions list (idle session) | Archives immediately: stops any live root worker (best-effort daemon `kill`), records key in `archivedSessionKeys` ([Session lifecycle](../../system/session-lifecycle.md)), hides row, and shows a 5-second **Undo** banner |
| Click **Undo** | Undo banner visible | Restores list visibility; does not restart stopped work or recover discarded pending UI state |
| Click **Reinstate** | Inside expanded `Retired (N)` footer | Reinstates bot ([Session lifecycle](../../system/session-lifecycle.md)) and refreshes the roster |
| Click **Restore** | Inside expanded `Archived (N)` footer | Removes key from `archivedSessionKeys` ([Session lifecycle](../../system/session-lifecycle.md)) and restores the session to the Sessions list |

## 5. Edge cases and invariants

- **Zero-token actions**: retire, reinstate, archive, undo, and restore never send prompts or spend model tokens.
- **Visibility-only recovery**: Reinstate, Restore, and Archive Undo restore list visibility only; they never restart stopped work or recover discarded pending UI state.
- **Non-destructive**: none of these actions delete session files, transcripts, or bot history. Voice clip retention is governed separately ([Voice](../../system/voice.md)).

## 6. Unshipped approved targets

- **Target T5(a) (not shipped).** Require confirmation before archiving a session when the root or a descendant is working, before stopping work or changing list state (see [Session lifecycle](../../system/session-lifecycle.md)). Listed in [targets](../../targets.md).
- **Target T5(b) (not shipped).** Provide a visible history entry for retired and superseded bot roots, separate from ordinary Sessions rows. Inspecting one uses its own durable session identity and shows its own clips; it does not change or reopen the bot's current conversation (see [Roster](../../system/roster.md), [Voice](../../system/voice.md)). Listed in [targets](../../targets.md).

## 7. Related components

- [Sidebar](../sidebar.md) — Bots and Sessions lists.
- [Rows](rows.md) — context menu items (`Retire Bot…` / `Archive Session`).
- [Session lifecycle](../../system/session-lifecycle.md) — daemon `kill`, `fleet.json` write, and `archivedSessionKeys`.
- [Roster](../../system/roster.md) — active vs retired/archived classification.
- [Voice](../../system/voice.md) — clip ownership and retention across retirement/rebirth.
