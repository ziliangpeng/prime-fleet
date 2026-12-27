# Subagents

Roster-derived subagent tree model, worker status and duration semantics, failed-descendant attention tracking, and read-only child attachment.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `SubagentTree`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: building the parent-child tree from the daemon roster, status classification, duration computation, failed-descendant attention state, read-only child attachment, and missing-child fallback.
- Does not own: tree panel layout, row rendering, quiet-children fold, filter, and tree keys → [Subagent tree](../ui/inspector/subagent-tree.md).
- Does not own: child header breadcrumb, task card, read-only footer, and summary layout → [Subagent view](../ui/conversation/subagent-view.md).
- Does not own: sidebar root-row red dot rendering → [Sidebar rows](../ui/sidebar/rows.md).
- Does not own: status-line `⑂` toggle rendering → [Status line](../ui/status-line.md).
- Does not own: `state.json` schema for the per-root seen failed-descendant id sets → [Persistence](persistence.md).

## 2. Model

### Tree construction

- Built from the daemon roster only (`list --all`); no session files are read.
- Works while the root and children are offline.
- Project each node's own optional thinking level from the [roster](roster.md#2-model), including updates or removal on roster refresh. Do not infer it from the model, worker state, or another node. For display, see [Subagent tree](../ui/inspector/subagent-tree.md).
- Linkage: a child row attaches to a parent when `parentSessionPath` matches the parent row's `sessionFile` and its `rlmDepth` is exactly one level deeper (`parent.rlmDepth + 1`); `rlmChildId` rides along on the node.
- Orphans: rows whose `parentSessionPath` matches no parent stay out of the tree.

### Status classification (shipped)

| Status | Condition |
|---|---|
| Active | Loaded worker reporting active execution, including `isBashRunning` even when other activity fields report idle |
| Failed | `taskState == "error"` or `statusLabel == "failed"` |
| Idle / unloaded | Neither active nor failed |

Visual indicators for each status live in [Subagent tree](../ui/inspector/subagent-tree.md).

### Duration semantics

| Worker liveness | Duration formula | Update behavior | Meaning |
|---|---|---|---|
| Loaded (running or idle, including a live root row) | `now - createdAt` (regardless of whether a task result is known) | Ticks once per second (`1 s`) without increasing roster polling; pauses/stops when panel is hidden or worker unloads | Elapsed time since session creation (not work time) |
| Unloaded (no live worker) | Frozen `lastActivityAt - createdAt` when both dates exist; omitted if either date is missing | Static | Approximate time from creation to last activity (not completion time or work duration) |

Clock skew (negative difference) clamps at zero. Duration formatting and accessibility rules live in [Subagent tree](../ui/inspector/subagent-tree.md).

## 3. States and transitions

| Viewing state | Entered when | Does | Leaves when |
|---|---|---|---|
| Root view | Sidebar row selected (tree selection resets to root), or user selects root in tree / clicks root breadcrumb | Displays root conversation; no child is selected, even when the root's live ID changes | User selects a child node in the tree |
| Live child view | User selects a child whose worker is loaded, or the viewed child comes online | Attaches to the child session read-only only while viewed | User navigates away (detaches child); child unloads (→ Summary view of the same child, even when its row changes from live ID to durable ID); child disappears from roster (→ Fallback). A worker replacement between refreshes keeps the same child selected |
| Unloaded child summary | User selects an offline child, or the viewed child unloads | Shows full task card plus final answer preview (from the parent's child-terminal notice data, the roster row, or the viewed child's own transcript captured when its worker stopped while viewed); never wakes or loads the child | User navigates away; child comes online (→ Live view of the same child, even when its row changes to a live ID) |
| Missing-child fallback | Viewed descendant disappears from the roster | Falls back to its parent if still listed, otherwise to the root. If the previous path identifies the missing child, displays a dismissible notice in the destination pane (root or child) | The notice clears when the user dismisses it, switches panes (including to another child), or selects another sidebar row |

## 4. Interactions and contracts

### Child attachment and read-only contract

- A loaded child is attached via [Daemon client](daemon-client.md) only while it is actively viewed in the main pane, and detached immediately on leaving.
- Nothing is ever sent to a child session.
- New children appearing in the roster never move the current selection.
- Opening a child's detail view fetches its active heartbeats (`cron_list` for the child's session id, issue #421), and a `heartbeats_changed` broadcast refreshes the viewed child's readout (issue #464); the result lands only on the child the fetch was started for, and leaving the child view (or the child falling back after disappearing from the roster) clears it. A failed or unsupported query just hides the readout.

### Failed-descendant attention

- A root's sidebar row displays a failed-descendant red dot while an unopened failed descendant exists ([Sidebar rows](../ui/sidebar/rows.md)).
- Clear a root's red dot when the visible Subagents panel opens or starts showing that root, including when the first roster arrives or the selection changes. A hidden panel (including while the BTW tab is displayed) does not clear the dot. The seen state is keyed by failure identity, not time: opening records the ids of the root's failed descendants (each row's live id and durable id) in `state.json` ([Persistence](persistence.md)), and the dot re-arms only when a failure with an unseen id appears — a roster refresh that only bumps an unloaded failed row's timestamps never re-arms it. When a seen descendant is observed running again, its ids leave the seen set, so a later failure of the same session re-arms the dot. When the roster confirms a durable Sessions row key for the same session, or a verified bot rename moves the row, the seen ids follow the row; a failed row that reappears under a different live session id stays seen.
- Opening a failed child clears that child's red dot.

## 5. Edge cases and invariants

- **No session file reads**: tree construction relies exclusively on `list --all` roster data.
- **No wake or load on offline children**: selecting an offline child shows its summary page only; it never enters the dwell or immediate wake flow ([Waking](waking.md)).
- **Read-only child sessions**: the app never sends prompts, steers, or follow-ups to a subagent child.
- **Orphan exclusion**: rows without a matching parent `sessionFile` at `rlmDepth - 1` are omitted from the tree.
- **Zero-clamped durations**: negative elapsed spans from clock skew clamp to `0`.

## 6. Unshipped approved targets

**Target T1 (not shipped).** Keep a reliably reported child task completion result separate from worker liveness and activity. Report completion only from a reliable explicit result signal — a worker can remain loaded and not executing even after its task completed. When no reliable result is available, show only known worker state and never infer completion or non-completion from idleness, unload, or absence of a worker. Also referenced in [Subagent tree](../ui/inspector/subagent-tree.md) and [Status line](../ui/status-line.md). Listed in [targets](../targets.md).

## 7. Related components

- [Subagent tree](../ui/inspector/subagent-tree.md) — renders tree rows, header counts, quiet-children fold, and keyboard navigation.
- [Subagent view](../ui/conversation/subagent-view.md) — renders the child header, task card, read-only footer, and summary page.
- [Sidebar rows](../ui/sidebar/rows.md) — displays the failed-descendant red dot on the root row.
- [Roster](roster.md) — supplies `list --all` rows used to build the tree.
- [Waking](waking.md) — confirms offline children never wake.
- [Persistence](persistence.md) — persists the per-root seen failed-descendant id sets.
