# Prime Fleet

A native macOS chat app for [Prime Agent](https://github.com/PrimeIntellect-ai/prime-agent) sessions that
are registered as FleetOS bots: one sidebar tab per bot, a chat pane with the bot's full output and an
input box. Pinned bots stay on top in your order; the rest are sorted by recent use.

Status: early prototype. See `requirements/` for what it does and `AGENTS.md` for how work is done.

## Build and test

Requires macOS 14+ and the Swift toolchain (Xcode Command Line Tools are enough).

```
scripts/test.sh             # unit tests
scripts/build.sh --install  # builds PrimeFleet.app and copies it to ~/Applications
python3 scripts/check_hygiene.py
```

`Fixtures/` holds fake data (fake roster, transcripts and a fake `prime-agent` CLI) used by tests
and demos; it never contains real session data. Run the app against an in-process fake daemon
without touching real bots via:

```
swift run PrimeFleet --fixtures     # or PRIME_FLEET_DEMO=1
```

`scripts/test.sh` adds the framework paths that Swift Testing needs when only Command Line Tools
are installed.

## Shortcuts

- `Cmd+Shift+X` — Pin / Unpin the selected bot (also in the **Bot** menu).
- `Cmd+1`…`Cmd+9` — Go to the N-th bot in the sidebar, Pinned first then Recent (also in the **Bot** menu).
- Hold `Cmd` — the first 9 sidebar rows show their `Cmd+N` shortcut number.

Package layout: `Sources/FleetCore` (logic, unit-tested), `Sources/PrimeFleet` (SwiftUI app).
