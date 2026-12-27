# AGENTS.md

Rules for every agent (and human) working in this repository.

## 0. PUBLIC REPOSITORY — no personal or company information (HARD)

This repository is **public**. Everything in it is visible to the world forever: files, git history,
Issues, PRs, comments, CI logs, screenshots and test fixtures. Deleting something in a later commit does
not remove it from history.

Never put any of these into the repository, commit messages, Issues, PRs or CI output:

- Real names of bots, sessions, people, teams, projects, employers or customers.
- Real conversation content, transcripts, logs or state files copied from a real machine.
- Absolute paths with a user name (`/Users/<name>/...`, `/home/<name>/...`), or any path that reveals how
  the owner's home folder is organised (personal project folders, output folders), host names, IP addresses,
  internal URLs or service names. Generic paths that are the same on every Mac or every Prime Agent install
  (`~/.prime/agent/...`, `~/Library/Application Support/...`, `~/Applications/`) are fine.
- Credentials of any kind: API keys, tokens, cookies, `.env` contents, SSH keys.
- Screenshots of a real fleet.

Instead:

- Derive all paths at runtime from the home directory (`FileManager.default.homeDirectoryForCurrentUser`).
  Document paths as `~/.prime/agent/...`.
- Test fixtures use obviously fake data (`bot-alpha`, `bot-beta`, `Hello from a fake bot.`).
- Run `python3 scripts/check_hygiene.py` before every commit and push. CI runs it too.
- Before pushing, read the full diff, not just the final file tree.

Never pass PR, Issue or commit text inline in a shell string (backticks and `$()` get executed and can
leak local paths). Write the text to a temp file and use `--body-file` / `git commit -F`.

If you find leaked data: stop, do not push, and tell the repository owner.

## 1. Commit identity

Commits use the owner's personal identity only: `Victor Ziliang Peng <ziliangdotme@gmail.com>`.
Never commit with a work or company email address. Check with `git log --format='%an <%ae>'` before pushing.

## 2. Workflow (lightweight software factory)

1. `requirements/` is the single source of truth for what the app does.
2. Work is planned as GitHub Milestones and Issues. Each Issue has: Objective, Requirement references,
   Scope, Non-goals, Dependencies (`Blocked by: #N` / `None`), Acceptance criteria, Tests.
3. One Issue = one PR, on branch `issue-<N>-<short-scope>`, PR body contains exactly one `Refs #N`.
   No direct pushes to `main` (except the initial bootstrap commit).
4. **Golden requirements gate (HARD).** Every PR that adds a feature or changes user-visible
   behaviour, architecture, protocol or persistence MUST update `requirements/` in the same PR,
   in the page that owns the rule (`requirements/README.md` shows how to find it). A rule has one
   home: change it there and link to it from other pages; do not restate it. Put new text into the
   matching section of the page template; never append a dated or issue-tagged bullet. When a
   component outgrows its page, give the part its own page and link it from its parent and from
   the index.
5. Each PR gets one independent, fresh-context reviewer. The reviewer MUST verify against
   `requirements/` that the PR accurately updates every affected golden requirement and does not
   regress any existing golden requirement. If either check fails, **BLOCK**. Other demonstrated
   problems also block a merge (unmet acceptance criterion, reproducible bug, missing tests,
   hygiene leak). Style preferences are non-blocking; record follow-ups as new Issues.
   The reviewer also checks that each change is in the owning page, follows the page template,
   and is not restated in a second page.
6. Every PR must have green CI (`.github/workflows/ci.yml`: hygiene, commit identity, macOS build + tests).
   The orchestrator merges only after review passes and CI is green, then closes the Issue.
7. No drive-by changes outside the Issue scope.
8. **Orchestration hierarchy (owner decision, 2026-12-27).** The main session does not run each change itself:
   every Issue is owned end-to-end by a dedicated manager sub-agent, which spawns its own
   implementation and review children (a depth-2 hierarchy). The main session only assigns Issues,
   grants open-PR slots, verifies merged results against real evidence (merge sha, Issue state,
   main CI), and reports to the owner. Inside a manager, routine reviews run on a cheaper reviewer
   model; the strongest model is used only for the final green-light. Task templates for impl and
   review children are maintained by the orchestrating session.

This is a prototype: favour simple, working code over completeness. It is expected to be rewritten.

## 3. Build and test

See `README.md`. Everything must build with the Swift toolchain from Xcode Command Line Tools
(no Xcode project required).

## 4. Language

All repository artifacts are in English.
