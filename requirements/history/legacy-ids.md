# Legacy requirement IDs

Frozen lookup table mapping the retired `P1..P13` (`product.md`) and `A1..A7` (`architecture.md`)
sections to the current top-down pages. New Issues, PRs, and comments reference page paths directly.

## Product (`P0..P13`)

| Legacy ID | Former title | Current pages |
|---|---|---|
| P0 | Intro | [overview.md](../overview.md) |
| P1 | Window layout | [ui.md](../ui.md) |
| P2 | Which bots are shown | [system/roster.md](../system/roster.md), [system/identity.md](../system/identity.md) |
| P3 | Sidebar ordering | [ui/sidebar.md](../ui/sidebar.md), [system/persistence.md](../system/persistence.md) |
| P4 | Sidebar | [ui.md](../ui.md), [ui/sidebar.md](../ui/sidebar.md), [ui/sidebar/rows.md](../ui/sidebar/rows.md), [ui/sidebar/lifecycle-actions.md](../ui/sidebar/lifecycle-actions.md), [ui/keyboard.md](../ui/keyboard.md), [system/roster.md](../system/roster.md), [system/identity.md](../system/identity.md), [system/persistence.md](../system/persistence.md) |
| P5 | Conversation pane | [ui/conversation.md](../ui/conversation.md), [ui/conversation/transcript.md](../ui/conversation/transcript.md), [ui/conversation/activity-trace.md](../ui/conversation/activity-trace.md), [ui/conversation/markdown-and-media.md](../ui/conversation/markdown-and-media.md), [ui/status-line.md](../ui/status-line.md), [ui/side-questions.md](../ui/side-questions.md), [ui/keyboard.md](../ui/keyboard.md), [system/agent-effort.md](../system/agent-effort.md), [system/session-controls.md](../system/session-controls.md), [system/voice.md](../system/voice.md) |
| P6 | Input | [ui/composer.md](../ui/composer.md), [ui/composer/popovers.md](../ui/composer/popovers.md), [ui/voice.md](../ui/voice.md), [ui/side-questions.md](../ui/side-questions.md), [ui/conversation/transcript.md](../ui/conversation/transcript.md), [ui/keyboard.md](../ui/keyboard.md), [system/sending.md](../system/sending.md), [system/conversation-model.md](../system/conversation-model.md), [system/agent-effort.md](../system/agent-effort.md), [system/session-controls.md](../system/session-controls.md), [system/identity.md](../system/identity.md), [system/voice.md](../system/voice.md), [system/waking.md](../system/waking.md), [system/diagnostics.md](../system/diagnostics.md) |
| P7 | Open in Terminal — REMOVED | [overview.md](../overview.md) (see removal note below) |
| P8 | Out of scope for v1 | [overview.md](../overview.md) |
| P9 | New session | [ui/sidebar/new-session.md](../ui/sidebar/new-session.md), [ui/keyboard.md](../ui/keyboard.md), [system/session-lifecycle.md](../system/session-lifecycle.md), [system/sending.md](../system/sending.md), [system/agent-effort.md](../system/agent-effort.md) |
| P10 | Subagent tree | [ui.md](../ui.md), [ui/inspector.md](../ui/inspector.md), [ui/inspector/subagent-tree.md](../ui/inspector/subagent-tree.md), [ui/conversation/subagent-view.md](../ui/conversation/subagent-view.md), [ui/conversation/transcript.md](../ui/conversation/transcript.md), [ui/side-questions.md](../ui/side-questions.md), [ui/status-line.md](../ui/status-line.md), [ui/visual-design.md](../ui/visual-design.md), [system/subagents.md](../system/subagents.md), [system/conversation-model.md](../system/conversation-model.md) |
| P11 | Waking | [system/waking.md](../system/waking.md), [ui/conversation.md](../ui/conversation.md), [system/subagents.md](../system/subagents.md), [system/voice.md](../system/voice.md) |
| P12 | Retire and Archive | [ui/sidebar/lifecycle-actions.md](../ui/sidebar/lifecycle-actions.md), [ui/sidebar/rows.md](../ui/sidebar/rows.md), [system/session-lifecycle.md](../system/session-lifecycle.md) |
| P13 | Prime Fleet interface | [ui.md](../ui.md), [ui/visual-design.md](../ui/visual-design.md), [ui/sidebar/rows.md](../ui/sidebar/rows.md), [ui/conversation/activity-trace.md](../ui/conversation/activity-trace.md), [ui/conversation/markdown-and-media.md](../ui/conversation/markdown-and-media.md) |

## Architecture (`A0..A7`)

| Legacy ID | Former title | Current pages |
|---|---|---|
| A0 | Intro | [README.md](../README.md) |
| A1 | Platform and build | [system/platform.md](../system/platform.md), [ui.md](../ui.md), [invariants.md](../invariants.md) |
| A2 | Paths | [system/platform.md](../system/platform.md), [invariants.md](../invariants.md) |
| A3 | Thin daemon client | [system.md](../system.md), [system/daemon-client.md](../system/daemon-client.md), [system/sending.md](../system/sending.md), [system/conversation-model.md](../system/conversation-model.md), [system/agent-effort.md](../system/agent-effort.md), [system/roster.md](../system/roster.md), [system/session-controls.md](../system/session-controls.md), [system/waking.md](../system/waking.md), [system/side-questions.md](../system/side-questions.md), [system/diagnostics.md](../system/diagnostics.md), [invariants.md](../invariants.md) |
| A4 | Roster | [system/roster.md](../system/roster.md), [system/subagents.md](../system/subagents.md), [system/side-questions.md](../system/side-questions.md) |
| A5 | Protocol baseline | [system/daemon-client.md](../system/daemon-client.md), [system/sending.md](../system/sending.md) |
| A6 | Persistence | [system/persistence.md](../system/persistence.md), [system/identity.md](../system/identity.md), [system/roster.md](../system/roster.md), [system/agent-effort.md](../system/agent-effort.md), [system/side-questions.md](../system/side-questions.md), [ui/side-questions.md](../ui/side-questions.md), [system/voice.md](../system/voice.md) |
| A7 | Safety | [invariants.md](../invariants.md), [system/session-lifecycle.md](../system/session-lifecycle.md), [system/voice.md](../system/voice.md), [ui/conversation/markdown-and-media.md](../ui/conversation/markdown-and-media.md) |

## Removal note: P7 (Open in Terminal)

P7 originally specified an AppleScript launcher for Terminal.app. It was removed because AppleScript
requires macOS Automation permission, with no replacement. The resulting non-goal ("no terminal
launcher; coexists with terminal clients") now lives in [overview.md](../overview.md).
