# Subagent view

Read-only child conversation or summary view that replaces the main pane when a descendant is selected in the subagent tree.

| | |
|---|---|
| Parent | [Conversation pane](../conversation.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentChildView`, `SubagentLinePresentation`; `FleetCore`: `SubagentTree`, `ChildConnectionPresentation` |

## 1. Purpose and boundaries

- Owns: child tinted header strip and clickable breadcrumb, collapsible task card, read-only live transcript footer, unloaded child summary page, and missing-child fallback notice display.
- Does not own: subagent tree panel, row disclosure, filter, and tree keyboard navigation → [Subagent tree](../inspector/subagent-tree.md).
- Does not own: `Cmd+[` (`Go to Parent Subagent`) shortcut binding → [Keyboard](../keyboard.md).
- Does not own: selection rule linking sidebar root and tree view target → [UI architecture](../../ui.md).
- Does not own: child attach/detach lifecycle, read-only rules, missing-child fallback algorithm, selection stability, tree construction, status axes, duration calculation, and failure dot clearing → [Subagents](../../system/subagents.md).

## 2. Model

```
+--------------------------------------------------------------+
| root › child › grandchild   [status] [model] [dur] [ctx] [◨] |  Tinted header strip
+--------------------------------------------------------------+
| ▾ Task card                                                  |  Collapsible task card
+--------------------------------------------------------------+
|                                                              |
|  Live read-only transcript   OR   Summary page (unloaded)    |  Body
|                                                              |
+--------------------------------------------------------------+
| Read-only — talk to the parent                      [⑂ N]   |  Read-only footer
+--------------------------------------------------------------+
```

- **Tinted header strip**:
  - Clickable breadcrumb (`root › child › grandchild`): clicking the root breadcrumb returns directly to the root (there is no separate return-to-root button); clicking an intermediate ancestor navigates to that node.
  - Metadata: status (matching help and VoiceOver descriptions with the tree row; see [Subagent tree](../inspector/subagent-tree.md)), model, duration (same [format and help/accessibility labels as the tree](../inspector/subagent-tree.md)), `ctx`, and a `sidebar.right` tree-panel toggle.
- **Collapsible task card**: shown above the live transcript when loaded, or shown in full on the summary page when unloaded (task text prepared by [Subagents](../../system/subagents.md)).
- **Status banner** (loaded child): a slim amber connection strip above the live transcript while the child attachment reconnects, or after a failed attach when items are already rendered (the standalone error state covers the empty case; see §3).
- **Read-only footer** (loaded child): replaces the composer with `Read-only — talk to the parent`, the counted `⑂` button, the child's model and `ctx` readouts, and — when the child has active heartbeats — a read-only `⏱` item using the same label convention as the root status bar ([Status line](../status-line.md); issue #421).
- **Summary page** (unloaded child): full task card plus the final answer preview from [Subagents](../../system/subagents.md); no wake and no load button.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Loaded child view | Selected child has a live worker | Tinted header, collapsible task card, live read-only transcript (uses [Activity trace](activity-trace.md)) with the reconnecting banner above it while reconnecting (items stay), read-only footer (`Read-only — talk to the parent`, `⑂`, model/`ctx`, and the child's `⏱` heartbeats when active); a failed attach shows the standalone `Unable to attach` state with **Retry**, or the banner with **Retry** when items are already rendered | User navigates away, child unloads, or sidebar row changes |
| Unloaded child summary | Selected child has no live worker | Tinted header, full task card, final answer preview; no wake, no load button | User navigates away, child loads, or sidebar row changes |
| Missing-child fallback | Viewed descendant disappears from the roster ([Subagents](../../system/subagents.md)) | Navigates to the fallback target and displays the missing-child notice when falling back to the root | User continues navigating |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click root breadcrumb (or root row in tree) | Viewing any descendant | Returns directly to the root conversation |
| Click ancestor breadcrumb | Viewing grandchild or deeper | Navigates to that ancestor |
| `Cmd+[` (`Go to Parent Subagent`) | Viewing a descendant | Moves up one level per press ([Keyboard](../keyboard.md)) |
| Click `sidebar.right` in child header or `⑂` in read-only footer | Child view active | Toggles the inspector panel ([Inspector](../inspector.md)) |
| Click **Retry** in the loaded child view | Child attach failed | Re-attaches at once (bypassing the roster backoff, [Daemon client](../../system/daemon-client.md)) without waking or loading the child |
| Open a failed child | Child has unopened failure | Clears the red dot ([Subagents](../../system/subagents.md)) |

## 5. Edge cases and invariants

- **No composer or wake controls**: child view never renders a composer, wake button, or load button; read-only child attachment, missing-child fallback, and selection stability are owned by [Subagents](../../system/subagents.md).
- **Status display is presentational only**: the reconnecting and failed-attach banners only reflect the child attachment state; attach, backoff, and retry behavior is owned by [Daemon client](../../system/daemon-client.md) and [Subagents](../../system/subagents.md).
- **Sidebar switch resets target**: switching the sidebar row resets the tree selection to the new root ([UI architecture](../../ui.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [UI architecture](../../ui.md) — sidebar root selection vs tree view target.
- [Conversation pane](../conversation.md) — root conversation replaced by child view.
- [Subagent tree](../inspector/subagent-tree.md) — tree panel, status semantics, and duration formatting.
- [Transcript](transcript.md) — clickable `Open ›` spawn line in the parent transcript.
- [Keyboard](../keyboard.md) — `Cmd+[` parent navigation shortcut.
- [Subagents](../../system/subagents.md) — tree model, child attach/detach, and failure state.
