# Milestones

## M1 — usable prototype

Dependency graph: (#1, #2) → (#3, #4, #5) → #6 → #7. #5 needs only #2.

| # | Title | Depends on |
|---|---|---|
| 1 | Daemon client spike: handshake, list, attach, prompt/steer/follow-up, open saved session | none |
| 2 | Scaffold: package, scripts, fixtures, empty window | none |
| 3 | FleetCore: roster (fleet.json + daemon session list) | 1, 2 |
| 4 | FleetCore: conversation model from snapshot + events, Markdown blocks | 1, 2 |
| 5 | FleetCore: ordering and persistence | 2 |
| 6 | UI: sidebar and read-only conversation | 3, 4, 5 |
| 7 | Send (follow-up/steer), wake offline bot, Open in Terminal | 6 |

The detailed Objective / Scope / Acceptance criteria live in each GitHub Issue.

## M2 — later (coarse)

Bot state line and open-question count in the sidebar; notifications and Dock badge; streaming output;
abort; terminal-attached indicator; settings UI.
