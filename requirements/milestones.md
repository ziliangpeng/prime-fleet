# Milestones

## M1 — usable prototype

Dependency graph: #2 → (#3, #4, #5 in parallel) → #6 → #7. #1 runs in parallel with #2–#6; #7 needs #1.

| # | Title | Depends on |
|---|---|---|
| 1 | Transport spike: choose the send channel | none |
| 2 | Scaffold: package, scripts, fixtures, empty window | none |
| 3 | FleetCore: roster | 2 |
| 4 | FleetCore: transcript parser, tailer, Markdown blocks | 2 |
| 5 | FleetCore: ordering and persistence | 2 |
| 6 | UI: sidebar and read-only conversation | 3, 4, 5 |
| 7 | Send, wake, Open in Terminal | 1, 6 |

The detailed Objective / Scope / Acceptance criteria live in each GitHub Issue.

## M2 — later (coarse)

Bot state line and open-question count in the sidebar; notifications and Dock badge; streaming output;
abort; terminal-attached indicator; settings UI.
