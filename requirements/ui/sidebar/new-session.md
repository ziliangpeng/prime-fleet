# New session

The `+` header button, quick-create flow, and options sheet for starting an ordinary non-bot Prime Agent session.

| | |
|---|---|
| Parent | [Sidebar](../sidebar.md) |
| Subpages | None |
| Code | `PrimeFleet`: `NewSessionFlow`, `NewSessionKeyMonitor`; `FleetCore`: `NewSessionKeyLogic`, `SessionCreator` |

## 1. Purpose and boundaries

- Owns: `+` button placement and tooltip, quick-create trigger, options sheet fields and controls, post-create focus/selection transition, and error/double-trigger UI handling.
- Does not own: `Cmd+N` / `Cmd+Shift+N` exact-match key monitoring and File menu rules → [Keyboard](../keyboard.md).
- Does not own: daemon `create` command, provisional-row rekeying, non-bot guarantee, and initial Interactive Agent Effort default → [Session lifecycle](../../system/session-lifecycle.md), [Identity](../../system/identity.md), [Agent Effort](../../system/agent-effort.md).

## 2. Model

```
Header:  [ Bots | Sessions (N) ]  [+]  [◧]
                                   ^
                        tooltip: "New session (⌥-click for options)"

Options sheet:
+------------------------------------------+
| Working directory: [ ~          ] [Pick] |
| Model (optional):  [ provider/model    ] |
|                      [Cancel]  [Create]  |
| Inline error (when failed)               |
+------------------------------------------+
```

- **`+` button**: small button in the sidebar header next to the Bots | Sessions segmented control, always shown on both the Bots and Sessions lists without shifting the segmented control when switching lists. Tooltip: `New session (⌥-click for options)`.
- **Sidebar menu items**: `New Session` (`Cmd+N`) and `New Session with Options…` (`Cmd+Shift+N`).
- **Options sheet**:
  - **Working directory**: text field plus a folder picker, defaulting to the home directory.
  - **Model (optional)**: text field accepting `provider/model` (empty means the daemon/CLI default).
  - **Actions**: `Create` and `Cancel`.
  - **Inline error**: shown inside the sheet when creation fails.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Idle | Sheet closed and no create in flight | `+` button ready | Quick create or options sheet triggered |
| Options sheet open | Option-click on `+`, `Cmd+Shift+N`, Sidebar › `New Session with Options…`, or failed quick create | Sheet with working directory, optional model, `Create` / `Cancel`, and any inline error; `Cmd+N` / `Cmd+Shift+N` do nothing while open | `Create` clicked or `Cancel` / sheet dismissed |
| Creating | Quick create or sheet `Create` submitted | `Create` button disabled; additional quick triggers ignored | Daemon `create` succeeds or fails |
| Created | Daemon `create` succeeds | Switches to **Sessions** if currently on Bots; new row appears at once (provisional row if roster lags), is selected and attached, and composer receives focus; first message is typed by the user as usual | Next user action |
| Error | Daemon unreachable, create rejected, or malformed model | Sheet stays open (or opens automatically if quick create failed) and shows the error inline | User edits and retries, or cancels |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click `+` or `Cmd+N` (or Sidebar › `New Session`) | No create in flight; options sheet closed | Creates immediately without opening the sheet, using the home directory and the daemon/CLI default model; works from Bots and switches to Sessions |
| Option-click `+` or `Cmd+Shift+N` (or Sidebar › `New Session with Options…`) | Options sheet closed | Opens the options sheet; works from Bots and switches to Sessions on creation |
| Click `Create` in sheet | Valid form and no create in flight | Disables `Create` and submits creation |
| Second quick trigger (`+` or `Cmd+N`) | Create already in flight | Does nothing (no second create, no sheet) |

## 5. Edge cases and invariants

- **No layout shift**: `+` is always visible on both Bots and Sessions so switching lists never shifts the segmented control.
- **No double creation**: an in-flight create disables `Create` in the sheet and ignores any second quick trigger.
- **Failed quick create recovery**: if a quick create fails, the options sheet opens automatically with the inline error so the user can inspect or adjust options.
- **User-typed first message**: creation never sends a message automatically; the composer is focused for the user to type.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Sidebar](../sidebar.md) — header layout and Sessions list.
- [Keyboard](../keyboard.md) — `Cmd+N` / `Cmd+Shift+N` exact-match monitor and File menu rule.
- [Composer](../composer.md) — focused immediately after creation.
- [Session lifecycle](../../system/session-lifecycle.md) — daemon `create` contract and non-bot guarantee.
- [Identity](../../system/identity.md) — provisional-row confirmation and rekeying.
- [Agent Effort](../../system/agent-effort.md) — Interactive default on new plain sessions.
