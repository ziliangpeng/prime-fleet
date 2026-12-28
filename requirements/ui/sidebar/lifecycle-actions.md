# Lifecycle actions

Sidebar UI for zero-token session and bot lifecycle actions: the row action button, Retire Bot dialog, Archive Session with Undo banner, and recovery footers.

| | |
|---|---|
| Parent | [Sidebar](../sidebar.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentSidebar`; `FleetCore`: `FleetViewModel`, `SessionKiller`, `FleetStore` |

## 1. Purpose and boundaries

- Owns: trailing `archivebox` row action button and tooltips, Retire Bot confirmation dialog, Archive Session Undo banner presentation, and collapsed `Retired (N)` / `Archived (N)` recovery footers with Reinstate / Restore buttons.
- Does not own: context menu entries (`Retire Bot…` / `Archive Session`) → [Rows](rows.md).
- Does not own: daemon `kill`, atomic `fleet.json` edits, `archivedSessionKeys` persistence, Undo window duration, and zero-token / visibility-only / non-destructive lifecycle invariants → [Session lifecycle](../../system/session-lifecycle.md), [Persistence](../../system/persistence.md).
- Does not own: voice clip retention rules → [Voice](../../system/voice.md).

## 2. Model

```
Row (hovered/selected):  ...  [archivebox]

Undo banner:             [ Session archived   [Undo] ]

Footer (Bot tabs):       ▸ Retired (N)
                           bot-alpha          [Reinstate]

Footer (Sessions):       ▸ Archived (N)
                           session-title      [Restore]
```

- **Row action button**: compact trailing icon button using SF Symbol `archivebox`, hidden at rest and shown while the row is hovered or selected on every row of every tab. Tooltip is `Retire bot` for bot rows and `Archive session` for ordinary session rows. When visible, the icon is exposed to assistive technology as a button labeled with the action and row name; accessibility activation invokes the same action as clicking the icon.
- **Retire dialog** (bot tabs): confirmation dialog titled `Retire <name>?`, explaining that it hides the bot from active bot tabs, tries to stop its worker, and keeps all files and history (0 tokens).
- **Retire warning**: a dismissible sidebar warning says the bot was retired but its worker stop could not be verified when the roster edit succeeded without a verified stop ([Session lifecycle](../../system/session-lifecycle.md)). A verified retirement can clear a warning from a prior stop of the same durable session, but does not dismiss an unrelated lifecycle message.
- **Undo banner**: banner with an **Undo** button shown for the archive Undo window ([Session lifecycle](../../system/session-lifecycle.md)).
- **Recovery footers**:
  - Bottom of bot tabs (**Bots**, **Long Running**, **Cron**): collapsed `Retired (N)` disclosure row (shown when at least one retired bot exists) that expands to list retired bots, each with a **Reinstate** button.
  - Bottom of **Sessions**: collapsed `Archived (N)` disclosure row (shown when at least one archived session exists) that expands to list archived sessions, each with a **Restore** button.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Row action hidden | Row neither hovered nor selected | `archivebox` hidden | Row hovered or selected |
| Row action visible | Row hovered or selected | Shows `archivebox` with row-specific tooltip (`Retire bot` / `Archive session`) | Row unhovered and deselected |
| Retire confirmation | `Retire bot` button or `Retire Bot…` context menu item clicked and no guard blocks Retire | Shows `Retire <name>?` confirmation dialog | Confirmed (invokes retirement in [Session lifecycle](../../system/session-lifecycle.md); if selected, moves selection to another active bot in the same tab, or none), cancelled, or refused at the final check |
| Retire blocked by Rebirth | Opening or confirming Retire is refused by the [Rebirth request guard](../../system/sending.md#rebirth-requests) | Shows the reason in a dismissible sidebar notice; no retirement occurs | Notice dismissed or replaced |
| Archived with Undo | `Archive session` button or `Archive Session` context menu item clicked on an ordinary session row in `S` or `B` | Invokes immediate archive ([Session lifecycle](../../system/session-lifecycle.md)) and shows the **Undo** banner | Undo window elapses or **Undo** clicked |
| Recovery footer collapsed | At least one retired bot (bot tabs) or archived session (Sessions) exists | Shows `Retired (N)` or `Archived (N)` disclosure row at bottom of list | User expands footer or count drops to 0 |
| Recovery footer expanded | User expands `Retired (N)` / `Archived (N)` | Lists retired bots with **Reinstate** or archived sessions with **Restore** | User collapses footer or last entry is reinstated/restored |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Confirm `Retire <name>?` | Any bot tab (`B`, `L`, `C`) | Invokes bot retirement ([Session lifecycle](../../system/session-lifecycle.md)); if the retired bot was selected, moves selection to another active bot in the same tab (or none) |
| Click `Archive session` / `Archive Session` | Ordinary session row in `S` or `B` | Archives immediately without confirmation ([Session lifecycle](../../system/session-lifecycle.md)) and shows the **Undo** banner |
| Click **Undo** | Undo banner visible | Invokes Archive Undo ([Session lifecycle](../../system/session-lifecycle.md)) and dismisses the banner |
| Click **Reinstate** | Inside expanded `Retired (N)` footer | Invokes bot reinstatement ([Session lifecycle](../../system/session-lifecycle.md)) |
| Click **Restore** | Inside expanded `Archived (N)` footer | Invokes session restore ([Session lifecycle](../../system/session-lifecycle.md)) |

## 5. Edge cases and invariants

- **Selection fallback on retire**: if the retired bot was selected, selection moves to another active bot in the same tab (or none).
- **Lifecycle invariants**: Undo window duration, zero-token execution, visibility-only recovery, and non-destructive storage are owned by [Session lifecycle](../../system/session-lifecycle.md); voice clip retention is owned by [Voice](../../system/voice.md).

## 6. Unshipped approved targets

- **Target T5a (not shipped).** Require confirmation before archiving a session when the root or a descendant is working, before stopping work or changing list state (see [Session lifecycle](../../system/session-lifecycle.md)). Listed in [targets](../../targets.md).
- **Target T5b (not shipped).** Provide a visible history entry for retired and superseded bot roots, separate from ordinary Sessions rows. Inspecting one uses its own durable session identity and shows its own clips; it does not change or reopen the bot's current conversation (see [Roster](../../system/roster.md), [Voice](../../system/voice.md)). Listed in [targets](../../targets.md).

## 7. Related components

- [Sidebar](../sidebar.md) — sidebar tabs (`B`, `S`, `L`, `C`).
- [Rows](rows.md) — context menu items (`Retire Bot…` / `Archive Session`).
- [Session lifecycle](../../system/session-lifecycle.md) — daemon `kill`, `fleet.json` write, and `archivedSessionKeys`.
- [Roster](../../system/roster.md) — active vs retired/archived classification.
- [Voice](../../system/voice.md) — clip ownership and retention across retirement/rebirth.
