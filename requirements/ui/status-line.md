# Status line

The compact metadata and control bar beneath the composer showing the selected session's model, thinking level, Agent Effort, activity detail, subagent count, heartbeats, queue counts, rebirth request button, context usage, and `/btw` toggle.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentComposer`, `StatusLineHoverTooltip`, `AgentEffortMenu`; `FleetCore`: `SessionStatus`, `HoverTooltipState`, `ContextStats`, `StatusActions` |

## 1. Purpose and boundaries

- Owns: status line item list and display formats, `ctx` warning threshold (>= 80%), 250 ms hover bubble and native fallback tooltip, `⑂` item forms/colors/tooltip, heartbeat readout and read-only popover, model/thinking/Agent Effort menus, context-window shrink warning dialog, read-only thinking labels, and the Rebirth request item (placement, appearance, warning-color sharing, eligibility visibility, confirmation dialog, request status display, and narrow-layout behavior).
- Does not own: daemon `set_model`, `set_thinking_level`, `get_session_stats`, and `heartbeats_changed` refresh contracts → [Session controls](../system/session-controls.md).
- Does not own: Agent Effort defaults, provenance, conversion promotion, and thinking-level sync → [Agent Effort](../system/agent-effort.md).
- Does not own: Side Question mode toggle behavior → [Side questions](side-questions.md).
- Does not own: subagent tree construction and failure tracking → [Subagents](../system/subagents.md).
- Does not own: Rebirth request delivery, guarded prompt, busy predicate, and final admission → [Sending](../system/sending.md).
- Does not own: strict Rebirth identity proof and Rebirth request-state lifetime → [Identity](../system/identity.md).

## 2. Model

```
[/btw]  [Model ▾]  [Thinking ▾]  [⚡ Balanced ▾]  [cron]  Rebirth  ctx 103k / 300k (34%)
```

Items that are false or empty are omitted.

| Item | Format / readout | Interactive | Notes |
|---|---|---|---|
| Model | `model.name`, falling back to `model.id` | Menu when editable; read-only offline | Shown offline when model is known |
| Thinking level | Selectable level, or read-only `always on`, `none`, `backend decides`, `unknown` | Menu when selectable; read-only otherwise | Shown offline when known; derived from model metadata even without `thinkingLevel` |
| Agent Effort | `⚡ Interactive`, `⚖️ Balanced`, `🔬 Deep` (checkmark on current tier) | Menu always shown, even offline or with no daemon status | Never switches models |
| Activity detail | Most specific state: `compacting`, `quota parked`, `running bash`, `running tools`, `streaming` | Read-only | Shown when active |
| Subagents (`⑂`) | `⑂ N` (running, accent), `⑂ M idle` (none running, secondary text), `⑂ 0` (dim) | Click toggles [Inspector](inspector.md) | Retained while root is offline if root has children; unopened failure tints `⑂` red (takes precedence) |
| Heartbeats / cron | One active job: label + schedule when known; multiple jobs: count | Click opens read-only popover listing active jobs | Includes agent-owned heartbeats not flagged by the roster |
| Queued messages | Queued count plus steering / follow-up counts | Read-only | Shown when nonzero |
| Rebirth | Plain native button `Rebirth`, small text chip at the same scale and padding as other status controls | Click opens the rebirth confirmation dialog | Placed immediately before `ctx`; shown for an eligible selected active bot only; ink-3 when quiet, palette amber alongside `ctx` at the shared warning threshold; not presented in production until the rebirth production gate clears (see Edge cases); VoiceOver label `Rebirth <name>`, hint `Opens a confirmation dialog` |
| Context (`ctx`) | `ctx 103k / 300k (34%)` | Non-interactive hover bubble (~250 ms) | Warning color at `>= 80%` of window; hidden when daemon omits stats; cumulative tokens/cost never shown inline |
| `/btw` toggle | `/btw` button | Click toggles [Side questions](side-questions.md) | Slate-teal when active, muted when inactive ([Visual design](visual-design.md)) |

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Context normal | `ctx` usage `< 80%` | Standard color `ctx <used> / <window> (<pct>%)` | Usage reaches `>= 80%` or stats absent |
| Context warning | `ctx` usage `>= 80%` | Warning color on `ctx` item | Usage drops below `80%` (e.g. compaction or larger model) |
| Context hover bubble | Pointer hovers over `ctx` for ~250 ms | Custom, non-interactive bubble above the status line: `Session total: 257k in / 2.4k out · $0.29` (cost shown only when reported) | Pointer leaves `ctx` |
| Native fallback tooltip | `ctx` is absent | Status line's native tooltip shows the same session totals | `ctx` becomes available |
| Thinking read-only | Fixed thinking (`always on`), off-only (`none`), routing alias (`backend decides`), or no levels available (`unknown`) | Non-menu label; if multiple levels are selectable but `off` is not, indicates `always on` without offering an off choice | Model changes to one with selectable levels |
| Model shrink confirmation | Model switch requires confirmation ([Session controls](../system/session-controls.md)) | Warning dialog naming both sizes before proceeding | User confirms or cancels |
| Heartbeat popover open | User clicks the heartbeat item | Read-only popover listing active jobs ([Session controls](../system/session-controls.md)) | Popover dismissed |
| Rebirth item shown | Selected row is an eligible active bot: strict identity proof holds ([Identity](../system/identity.md)), the target is not busy ([Sending](../system/sending.md)), and no Rebirth request is in flight for its durable ID | Quiet `Rebirth` button immediately before `ctx` | Any eligibility condition fails, a request for the durable ID is already in flight, or the row is replaced |
| Rebirth item hidden | No selection, target offline/attaching/busy, non-bot projected row, retired/history/child view, or a request already in flight for the durable ID | Item not shown; while a request is in flight only its scoped status shows, never an actionable button | Eligibility re-established |
| Rebirth confirmation dialog | User clicks the Rebirth item | Native modal alert or sheet titled `Ask <name> to start a rebirth?` with body `This asks the bot to start a fresh session with the same name. If it completes, the old session ends and its history is kept. A completed rebirth cannot be undone.` and actions `Cancel` and `Ask to Rebirth` (destructive, not default); scoped to the originating bot; rechecks eligibility and identity at presentation even if the button was previously visible | Cancel, Esc, or explicit Confirm; a selection or identity change closes the dialog without dispatching (zero prompts sent) |
| Rebirth request status | User explicitly confirms the dialog | Scoped status on the original bot: `Requesting rebirth…` during delivery, `Rebirth requested…` if accepted, or `Delivery not confirmed; check this conversation.` when delivery is unknown | Status changes according to [Sending](../system/sending.md) |
| Rebirth request not sent | Delivery outcome is proven non-dispatch or non-admission ([Sending](../system/sending.md)) | Scoped status `Rebirth request not sent.` on the original bot; the request guard is released and the item is actionable again for a new explicit confirmation — no automatic retry | User explicitly confirms again, or eligibility is lost |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Pick model in Model menu | Model editable | Invokes model switch ([Session controls](../system/session-controls.md)); shows the warning dialog naming both sizes when required; displays refusal as an error line |
| Pick thinking level | Model has selectable thinking levels | Invokes thinking-level switch with no dialog ([Session controls](../system/session-controls.md)); displays refusal as an error line |
| Pick Agent Effort tier | Any selected session (online or offline) | Saves tier (`⚡ Interactive`, `⚖️ Balanced`, or `🔬 Deep`); adjusts thinking level when online with confirmed selectable levels, without switching models ([Agent Effort](../system/agent-effort.md)) |
| Hover `⑂` item | Subagent toggle visible | Tooltip lists running and idle totals with up to five names each, a `+M more` suffix if needed, the unopened failure notice when applicable, and the panel shortcut (`Cmd+Option+I`) |
| Click `⑂` item | Root session selected | Toggles the [Inspector](inspector.md) without stealing composer focus |
| Click heartbeat item | Active heartbeats present | Opens read-only heartbeat popover and triggers refresh |
| Click Rebirth item | Item shown | Opens the rebirth confirmation dialog; sends nothing |
| Activate `Ask to Rebirth` | Dialog open; what counts as activation and how `Esc` / `Return` / focus behave are owned by [Keyboard](keyboard.md) | Claims the request and dispatches it through [Sending](../system/sending.md) |

## 5. Edge cases and invariants

- **Offline resilience**: offline rows still show known model, read-only thinking readout, Agent Effort menu, and roster-driven `⑂` toggle.
- **Older daemons**: optional stats fields degrade cleanly — missing context stats simply hide `ctx` and expose totals via the native fallback tooltip.
- **Switch policy**: confirmation thresholds, unknown-size handling, non-destructive thinking switches, and post-switch refreshes are owned by [Session controls](../system/session-controls.md).
- **Thinking override independence**: owned by [Agent Effort](../system/agent-effort.md).
- **Rebirth production gate**: the Rebirth item and its request path are hard-disabled in production at both layers — the item is not presented, and final admission refuses the request even if reached — until the bot-side rebirth procedure this request delegates to is corrected and verified by that procedure's owner, including an isolated handoff verification. Production never opts in; only an isolated demo environment or unit tests exercise the full flow against fixtures ([Sending](../system/sending.md)).
- **Rebirth warning color**: the item shares the `ctx` warning threshold (the displayed, rounded whole percent, `>= 80%`); at or above it the button and `ctx` both use palette amber, never red. Missing stats hide only `ctx` and keep the native totals fallback tooltip; an otherwise eligible button stays quiet in that trailing group.
- **Rebirth stats binding (fixture only)**: the warning color follows the current attachment's
  context stats. The Rebirth gate also enables clearing or ignoring stale results when an
  attachment or session is replaced, including under the same row key, and prevents context
  initialization from a superseded attach after delayed Effort sync. With the gate off, ordinary
  context refresh behavior is unchanged.
- **Rebirth narrow layout**: `Rebirth` and `ctx` stay unbroken, untruncated, and accessible. When the trailing group no longer fits at roughly 300 pt of actual composer width (measured after sidebar, inspector, and padding), the pair moves to a compact second control line ahead of any metadata that would squeeze their width. No whole-window breakpoint, no icon-only fallback, no larger window minimum, and no change to today's layout when there is no Rebirth item; existing controls and the `ctx` tooltip are preserved.
- **Rebirth and a missed side-question completion**: an unstamped main-stream BTW broadcast
  can keep the action hidden even after Retry or a same-live-ID relaunch. This includes the
  echo of a local run with a stamped ACK, or a main-stream `running` applied after the dedicated
  terminal when the main terminal is lost. The main stream remains independently observable;
  no timeout guesses that the unbound marker ended.
  A matching terminal or close can clear the mark. So can a list started after the latest
  running observation, if it proves an unambiguous matching saved-only root or a unique ready
  different-live successor for the known store. Missing, ambiguous, and recovering rows are not
  proof. Restarting Fleet clears the in-memory veto, not the daemon's work. Local
  ACKs can also lack a verified process stamp; see [Side questions](../system/side-questions.md).
- **Unobservable prompt withdrawal**: a direct prompt may be acknowledged, then withdrawn by
  another client's Abort before any echo or observable queue update. A same-worker idle display
  does not prove withdrawal. Fresh attachment and idle evidence can restore eligibility after a
  verified stop, live-ID replacement, or replacement of a known worker instance.
- **Echo omitted by history compaction**: if a prompt was delivered while Fleet was detached,
  the next attach may omit its echo after compaction (or windowing if negotiated). Rebirth can
  stay hidden until a distinct matching echo, a verified stop or live-ID replacement, or replacement
  of its known worker instance. An unknown instance cannot be cleared by a same-ID relaunch.
  Empty or newer history alone is not a delivery receipt.
- **Release enablement: local BTW ACK can be attributed to the wrong worker**. If worker A
  crashes and B takes the same live/store IDs before Fleet sees a close or new list, B can
  accept a local start while Fleet still sees A's unchanged main attachment. The start ACK and
  BTW frames carry no instance ID. If the main `running` echo is missed, a fresh B list can
  retire the A-stamped marker and suppress later dedicated progress. The fixture gate can then
  show Rebirth while the BTW still runs. Production stays hard-off. Before enablement, choose
  and verify in isolation either unbound local ACK evidence (more conservative blocking) or a
  daemon start ACK with a verifiable worker instance.
- **Unknown process ownership**: a background or pre-attach local prompt or side question may
  have no verified worker-instance stamp. If it settles without a known outcome, an idle
  same-live-ID relaunch alone cannot release the veto. Matching terminal or delivery evidence,
  proven non-admission, or a verified stop or change of live ID can release it. See
  [Sending](../system/sending.md) and [Side questions](../system/side-questions.md).
- **Unadvertised work**: the daemon does not report detached kernel background Bash handles as
  user Bash work. A cross-client `execute_bash_and_wait` run is visible as user Bash work in a
  fresh list, but emits no start/end event, so a start after the final list sample may be missed.
  The daemon also does not advertise restored next-turn prefixes; they cannot start a
  turn alone but can be included with the next prompt. Background auto-refine after a compaction
  can also run outside the advertised turn state without a start or end frame. Local idle does not
  prove any of this work is absent; these limitations are separate from the production gate above.
- **Rebirth dialog scope**: the originating bot's dialog closes without dispatching when its
  [confirmation token is invalidated](../system/identity.md#rebirth-request-identity), including
  when the selected identity changes or the attachment is lost or replaced. Dismissal restores
  focus without triggering an action. [Keyboard](keyboard.md) owns focus traversal, activation and
  modal key handling.

## 6. Unshipped approved targets

- **Target T1 (not shipped).** Keep a reliably reported child task result separate from worker liveness in subagent status readouts (see [Subagents](../system/subagents.md)). Listed in [targets](../targets.md).
- **Target T4 (not shipped).** Keep an explicit bot Agent Effort preference across verified rebirth and rename (see [Agent Effort](../system/agent-effort.md)). Listed in [targets](../targets.md).

## 7. Related components

- [Composer](composer.md) — sits directly above the status line.
- [Popovers](composer/popovers.md) — `/model` and `/thinking` share the same switch actions and warning dialog.
- [Inspector](inspector.md) — toggled by the `⑂` item.
- [Side questions](side-questions.md) — toggled by the `/btw` button.
- [Session controls](../system/session-controls.md) — daemon commands, stats fetch cadence, and heartbeat refresh.
- [Agent Effort](../system/agent-effort.md) — tier defaults, provenance, and thinking sync.
- [Subagents](../system/subagents.md) — tree counts and unopened failure state.
- [Sending](../system/sending.md) — rebirth request delivery, guarded prompt, busy predicate, and final admission.
- [Identity](../system/identity.md) — strict rebirth identity proof and rebirth request-state lifetime.
