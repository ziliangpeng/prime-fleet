# Requirements

`requirements/` is the single source of truth for Prime Fleet. Issues and PRs reference the affected
page paths (for example `requirements/ui/sidebar/rows.md`) and update this directory in the same PR
when behaviour, architecture, protocol, or persistence changes.

## Reading order

1. [Overview](overview.md) — what Prime Fleet is, glossary, scope, and non-goals.
2. [UI architecture](ui.md) and [System architecture](system.md) — the window model, layers, and component maps.
3. Component pages under `ui/` and `system/`, then their subpages.
4. [Invariants](invariants.md) and [Unshipped targets](targets.md) — cross-cutting rules and approved targets.

## Ownership rule

- A `ui/` page owns what the user sees and does: layout, wording, visible states, and local keys.
- A `system/` page owns what is true: data, identity, state machines, daemon commands, and persisted keys.
- When a feature spans both halves, it has two pages with the same name (for example `ui/voice.md` and `system/voice.md`). The UI page links to the system page for the rule and never restates it.
- One home per rule: numbers, literal strings, and keyboard shortcuts are defined in one page only. Other pages link with a relative path.

## Legend

- **Engineering invariant**: defines a constraint without freezing its implementation.
- **Target T<n> (not shipped)**: approved target behaviour, not a claim about the current release. Every unshipped target lives in Section 6 of its owning page(s) and is indexed in [targets.md](targets.md).

## How to change requirements

- Every component page under `ui/` and `system/` uses the 7-section template:
  1. `Purpose and boundaries`
  2. `Model`
  3. `States and transitions`
  4. `Interactions and contracts`
  5. `Edge cases and invariants`
  6. `Unshipped approved targets`
  7. `Related components`
- Write `None.` in any empty section so omissions are explicit.
- Describe the present. Do not append dated notes, issue numbers, or "REMOVED" sections; git and `history/` hold the history.
- Use tables for states, key bindings, schemas, and precedence rules.
- When a target ships, move its rule from Section 6 into Sections 1–5 and remove its row from [targets.md](targets.md) in the same PR.
- When a page grows past about 150 lines or a part acquires its own state table, split it into a subpage and link it from its parent and from this index.

## Index

### Top-level

| Page | Owns |
|---|---|
| [overview.md](overview.md) | Product definition, glossary, scope, non-goals |
| [ui.md](ui.md) | Window, columns, selection and view target, UI component map, single-interface rule |
| [system.md](system.md) | Layers, dependency direction, service ownership, system component map |
| [invariants.md](invariants.md) | Cross-cutting rules without a single component owner |
| [targets.md](targets.md) | Index of approved unshipped targets (links only) |

### UI (`ui/`)

| Page | Owns |
|---|---|
| [ui/sidebar.md](ui/sidebar.md) | Sidebar header, list switch, row sections, ordering |
| [ui/sidebar/rows.md](ui/sidebar/rows.md) | Row anatomy, row state table, tint precedence, badges, context menu |
| [ui/sidebar/new-session.md](ui/sidebar/new-session.md) | `+` button, quick create, options sheet, error states |
| [ui/sidebar/lifecycle-actions.md](ui/sidebar/lifecycle-actions.md) | Row action button, retire dialog, archive and Undo banner, recovery footers |
| [ui/sidebar/quick-search.md](ui/sidebar/quick-search.md) | Cross-tab bot/session quick-search overlay, live matching, overlay keys, focus restoration |
| [ui/conversation.md](ui/conversation.md) | Main pane header, body states, follow-the-bottom, history window, Continue control |
| [ui/conversation/transcript.md](ui/conversation/transcript.md) | Transcript item types, pending bubbles, spawn line, timestamps, streaming indicator |
| [ui/conversation/activity-trace.md](ui/conversation/activity-trace.md) | Collapsed activity groups, two disclosure levels, detail cards, accessibility |
| [ui/conversation/markdown-and-media.md](ui/conversation/markdown-and-media.md) | Markdown elements, bot links, tables, inline SVG, local images, passive-media invariant |
| [ui/conversation/subagent-view.md](ui/conversation/subagent-view.md) | Child header and breadcrumb, task card, read-only footer, summary page |
| [ui/composer.md](ui/composer.md) | Editor keys, send button, quick reply, quote, draft restore |
| [ui/composer/popovers.md](ui/composer/popovers.md) | Slash command popover and bot mention popover |
| [ui/voice.md](ui/voice.md) | Mic and Stop control, recording strip, clip bubble states |
| [ui/side-questions.md](ui/side-questions.md) | BTW mode entry/exit, inline card, inspector tab, responsive layouts |
| [ui/status-line.md](ui/status-line.md) | Status items and formats, menus, tooltips, heartbeat popover, rebirth request button and dialog |
| [ui/inspector.md](ui/inspector.md) | Responsive inspector placement, top height bounds, tabs, resize, visibility |
| [ui/inspector/subagent-tree.md](ui/inspector/subagent-tree.md) | Subagent tree rows, header counts, quiet-children disclosure, filter, tree keys |
| [ui/keyboard.md](ui/keyboard.md) | Global shortcut registry, menus, focus cycle, Esc precedence |
| [ui/visual-design.md](ui/visual-design.md) | Palette, status color language, tints, motion, media canvas, icon |
| [ui/design-decisions.md](ui/design-decisions.md) | Record of explicitly chosen UI design options (links only; owns no rules) |

### System (`system/`)

| Page | Owns |
|---|---|
| [system/platform.md](system/platform.md) | Targets, build, test, signing, runtime paths and overrides |
| [system/platform/deployment.md](system/platform/deployment.md) | Install/swap/rollback via `scripts/deploy.sh`: recording-safe deploy, backups, status, rollback scope |
| [system/agent-control.md](system/agent-control.md) | Local app control socket, read endpoints, CLI |
| [system/daemon-client.md](system/daemon-client.md) | Discovery and cache, connection, attach/detach, protocol baseline |
| [system/roster.md](system/roster.md) | Bot and session classification, row state, row fields, refresh cadence, failure rule |
| [system/staff-roster.md](system/staff-roster.md) | `staff.json` schema, failure rule, reporting tree |
| [system/identity.md](system/identity.md) | Keys per list, rebirth, rename, provisional rekey, identity and lifetime table, Continue attachment identity |
| [system/persistence.md](system/persistence.md) | `state.json` schema, defaults, migration, atomic writes |
| [system/conversation-model.md](system/conversation-model.md) | Snapshot and live events to transcript items, spawn line sources, Continue failure evidence |
| [system/transcript-cache.md](system/transcript-cache.md) | Bounded in-memory copies of verified root transcripts |
| [system/sending.md](system/sending.md) | Wire command, send mode, pending tracking, identity rules, wake-then-send, rebirth request delivery |
| [system/sending/continue.md](system/sending/continue.md) | Continue prompt, sampled-idle and local-work admission, outcomes |
| [system/waking.md](system/waking.md) | Dwell wake state machine, wake path, failure rule |
| [system/session-lifecycle.md](system/session-lifecycle.md) | Create, retire, reinstate, archive, restore; the single roster write |
| [system/session-controls.md](system/session-controls.md) | Model and thinking switch policy, stats, heartbeats, command catalog |
| [system/subagents.md](system/subagents.md) | Tree model, status axes, durations, attention rule, child attach |
| [system/voice.md](system/voice.md) | Audio capture, clip store, transcription, delivery, retention, credentials |
| [system/side-questions.md](system/side-questions.md) | Side-question wire protocol, thread state, isolation from main transcript |
| [system/diagnostics.md](system/diagnostics.md) | Local turn latency trace, echo matching, allowed trace fields |
| [system/diagnostics/otlp-metrics.md](system/diagnostics/otlp-metrics.md) | Opt-in daemon and sidebar metrics, OTLP schema and export lifecycle |

### History (`history/`)

| Page | Owns |
|---|---|
| [history/milestones.md](history/milestones.md) | Original delivery plan (historical; does not override current requirements) |
| [history/legacy-ids.md](history/legacy-ids.md) | Frozen mapping from legacy `P1..P13` / `A1..A7` IDs to the current pages |
