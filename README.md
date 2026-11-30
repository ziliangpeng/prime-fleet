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
