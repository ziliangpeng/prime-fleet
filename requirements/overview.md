# Overview

Prime Fleet is a native macOS chat app for Prime Agent sessions, including sessions registered as
FleetOS bots.

## Glossary

| Term | Meaning |
|---|---|
| **Bot** | An active FleetOS bot entry in `fleet.json` (keyed by bot name; see [system/roster.md](system/roster.md)). |
| **Session** | An ordinary non-bot root Prime Agent session (`rlmDepth` 0) listed by the daemon (keyed by session ID). |
| **Root** | A top-level Prime Agent session (`rlmDepth` 0), as opposed to a spawned subagent. |
| **Subagent** | A child or deeper descendant session spawned under a root ([system/subagents.md](system/subagents.md)). |
| **Worker** | A live daemon process backing a session (`workerState` present in the daemon session list). |
| **Online** | A session for which the daemon currently reports a live worker. |
| **Working** | A session whose root or any subagent is actively running work. |
| **Rebirth** | Replacing a bot's backing session with a new `sessionId` under the same bot name ([system/identity.md](system/identity.md)). |
| **Archive** | Hiding a root session from active lists in Prime Fleet via `archivedSessionKeys` ([system/session-lifecycle.md](system/session-lifecycle.md)); distinct from daemon-side session lifecycle state ([system/roster.md](system/roster.md)). |

## Scope and non-goals

- **No terminal launcher.** Prime Fleet does not launch Terminal.app via AppleScript (that requires
  macOS Automation permission). The app coexists with terminal clients attached to the same session
  ([system/daemon-client.md](system/daemon-client.md)).
- **Out of scope for v1:**
  - Aborting a turn.
  - Showing bot state files or question counts.
  - Notifications or Dock badges.
  - App-owned bot creation, rebirth and rename. A rebirth request instead asks the live bot
    through the fixture-only status-line Rebirth button
    ([ui/status-line.md](ui/status-line.md), [system/sending.md](system/sending.md)). Retire and
    reinstate are covered in [ui/sidebar/lifecycle-actions.md](ui/sidebar/lifecycle-actions.md)
    and [system/session-lifecycle.md](system/session-lifecycle.md).
  - Archived sessions beyond archive/restore (the Sessions list shows drafts and live/saved
    sessions only; see [system/roster.md](system/roster.md)).
  - History of previous sessions of a reborn bot inside its current Bots conversation (standalone
    access is governed by [ui/sidebar/lifecycle-actions.md](ui/sidebar/lifecycle-actions.md)).
  - Remote Markdown images, attachment uploads, and attachment management (local images and inline
    SVG are covered by [ui/conversation/markdown-and-media.md](ui/conversation/markdown-and-media.md)).
  - Search.
  - Settings UI (settings are edited in the state file; see [system/persistence.md](system/persistence.md)).
  - Menu bar icon.
  - Login item.
  - Developer ID signing.
