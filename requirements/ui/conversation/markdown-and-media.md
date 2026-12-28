# Markdown and media

Rendering rules for Markdown elements, bot links, responsive tables, inline SVG diagrams, and local images inside assistant responses.

| | |
|---|---|
| Parent | [Conversation pane](../conversation.md) |
| Subpages | None |
| Code | `FleetCore`: `Markdown`, `BotLink`, `InlineMedia`, `MarkdownTableLayout`; `PrimeFleet`: `AssistantMarkdownView`, `MarkdownBlocksView`, `InlineMediaView`, `ResponsiveMarkdownTable` |

## 1. Purpose and boundaries

- Owns: supported Markdown element set, in-app `@<bot-name>` links in assistant Markdown in the root transcript, child transcript and side-question answers (current active bots only), responsive table wrapping and horizontal-scroll threshold, inline `svg` fence rendering and lightbox, local standalone image resolution/validation/placeholders/actions, media sizing limits, and the passive-media security invariant.
- Does not own: media canvas background colors (white in light mode, warm off-white in dark mode) → [Visual design](../visual-design.md).
- Does not own: assistant bubble alignment and text selection → [Transcript](transcript.md).

## 2. Model

- **Supported Markdown elements**: paragraphs, bullet and numbered lists, headings, fenced code, tables, standalone images, bold, italic, inline code, and links.
- **Bot link**: a rendered `@<bot-name>` mention that opens the named bot in the app. Plain-text surfaces do not render bot links.
- **Inline SVG diagram block**:
  - Header controls: `Diagram` / `Source` switch, copy source action, copy image action, and expandable lightbox trigger.
  - Canvas: rendered diagram on the media canvas ([Visual design](../visual-design.md)).
- **Local image block**:
  - Rendered image (with alt text shown when present) on the media canvas, with actions to expand (lightbox), copy, open in the default app, or reveal in Finder.
  - Placeholder card (non-error style) showing source and reason when an image cannot be displayed.
- **Responsive table**: spans the full available conversation width even where prose has a narrower reading measure.

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| In flight | An assistant reply is still open, or a side-question answer is running | No bot links; shortened (elided) text never has bot links | Authoritative assistant end event, history load, or side-question answer finished in this view |
| Final | The assistant's own end event arrives (including an abort or failure with text), the reply is loaded from history, or the side-question answer is marked complete, cancelled or failed in this view | Eligible mentions become links in the exact text shown. For side questions, a local stream or stop error can finish the answer in this view without proving the daemon stopped | — |
| Retained partial | Reply text is kept without the assistant's own end event (e.g. another message starts, the turn ends, compaction interrupts it, the connection drops, the row goes offline, or reconnect supplies no end event) | The retained row stays unlinked | A full history load can replace the row. If an assistant end event follows without a new in-flight reply, it adds a new final row and the committed partial remains unlinked |
| SVG diagram mode | Complete, decodable `svg` fence (default) | Renders diagram on media canvas with `Diagram`/`Source` switch, copy source, copy image, and lightbox | User switches to `Source` |
| SVG source mode | User toggles `Source` on a valid `svg` fence | Shows raw SVG source code with switch back to `Diagram` | User switches to `Diagram` |
| SVG plain code fallback | Incomplete (e.g. streaming) or invalid `svg` fence | Renders as plain fenced code block | Fence completes and decodes cleanly |
| Local image loaded | Standalone Markdown image resolves to a readable local file of a supported type <= 20 MiB | Displays image without upscaling (max 420 pt high) with alt text when present and actions | — |
| Local image placeholder | Image is remote, missing, unsupported type, > 20 MiB, or unreadable | Shows compact non-error placeholder with the source and reason | — |
| Lightbox open | User expands a valid SVG diagram or loaded local image | Enlarged view; lightbox may enlarge SVGs, never rasters | User closes lightbox |

## 4. Interactions and contracts

| Trigger | Condition | Result |
|---|---|---|
| Click a bot link | Bot is in the sidebar | Uses the same VM selection operation as [Quick Search](../sidebar/quick-search.md) confirm (not its overlay or focus handling). It opens the bot's own tab: a Long Running bot opens in `L`, its Bots projection is not the link target ([Sidebar](../sidebar.md)) |
| Click a stale bot link | Bot is no longer in the sidebar | Shows a dismissible `<name> is not in the sidebar.` notice, without changing selection, calling the daemon or writing state |
| Toggle `Diagram` / `Source` | Valid `svg` fence | Switches between rendered SVG diagram and raw source |
| Copy source / Copy image | Valid `svg` fence | Copies SVG source text or rendered image to clipboard |
| Expand (lightbox) | Valid `svg` fence or loaded local image | Opens lightbox (enlarges SVG; does not upscale raster images) |
| Copy / Open in default app / Reveal in Finder | Loaded local image | Performs the explicit user-requested clipboard, open, or Finder reveal action |
| Resize conversation pane | Markdown table rendered | Uses full conversation width and wraps cells; enables horizontal scrolling only when the pane cannot fit all columns at the readable minimum of 60 pt per column, plus gaps and insets |

Bot links in the active transcript (root or subagent child) are keyboard stops in the window Tab cycle ([Keyboard](../keyboard.md)): `Tab` steps through them in transcript order and `Return` / keypad `Enter` activates the focused link with the same VM selection operation as the click row (`Space` is not bound). Links in the side-question panel stay click-only. In-flight, elided, and retained-partial replies render no links, so they add no stops. A focused link is exposed to assistive technology with the spoken label `bot link @<name>`, but there is no verified VoiceOver link access. Activating a bot link by either route adds no daemon calls or writes beyond normal selection; it never sends, stops or kills a session, or changes the fleet roster.

## 5. Edge cases and invariants

- **Name matching**: only a whole `@` token matches. The token consumes ASCII letters, digits, `_` and `-`; a valid bot name contains only lowercase ASCII letters, digits and `-`. A combining mark attached to or following the token makes it ineligible; do not link the undecorated prefix. Retired bots and previous names never link ([Identity](../../system/identity.md)).
- **Boundaries**: `@` can follow start of text, whitespace, a CJK letter, emoji, a symbol or punctuation other than a letter/digit or any of `` ! # $ % & * + - / = ? ^ _ ` { | } ~ . @ ``. A preceding straight or curly apostrophe only opens a mention after start, whitespace, an opening bracket or double quote, or a CJK letter. A token cannot be followed by `@`, a dot plus an ASCII letter/digit, or a non-CJK letter/digit. CJK here includes Han ideographs, Hiragana, Katakana (including phonetic extensions and halfwidth forms), and Hangul (syllables and Jamo, including compatibility, extended and halfwidth forms). Fullwidth Latin letters and digits do not count as CJK letters; fullwidth brackets still count as punctuation.
- **Exclusions**: fenced or indented code never links. A mention cannot overlap inline code or an authored link, even if the authored link is stripped; adjacency alone — a span or link ending exactly at the mention's start, or starting exactly at its end — never suppresses it. Bot links are also suppressed throughout any list, quote, table or other rendered block whose source could contain code the renderer did not separate. A possible fence suppresses bot links for the rest of the reply or answer unless its rendered code block starts with an unindented fence and ends with its matching closer. The app does not infer where an ambiguous fence ends. Closed inline backtick spans follow the inline-code rule, not the fence rule. This can leave some ordinary mentions unlinked; it does not change the displayed Markdown or ordinary links. Raw HTML-like tags and comments render as literal text and do not prevent bot links.
- **Indented code content**: indented code blocks render byte-exact content. The parser removes only the leading whitespace that forms the 4-column code indent (a tab counts as one character covering 4 columns); content characters are never dropped.
- **Bot-link invariant**: only the app creates bot links. Authored links using the reserved `primefleet-bot` scheme render as non-link text regardless of case or escaping. The reserved scheme never reaches the system or a browser. Other link schemes keep their normal handling.
- **Local-only image paths**: standalone Markdown images load only from local files. Accepted path forms are absolute paths, home-relative paths (`~/...`), local `file://` URLs, and paths relative to the viewed session's working directory when known.
- **Supported image types and size cap**: PNG, JPG/JPEG, GIF, WebP, TIF/TIFF, HEIC, and SVG, no larger than 20 MiB.
- **Sizing bounds**: inline diagrams and local images fit the transcript without upscaling, up to 420 pt high; the lightbox may enlarge SVGs, not rasters.
- **Passive-media invariant** (indexed in [Invariants](../../invariants.md)): media rendering is strictly passive. Inline and local SVG must not execute scripts, load external references, or make network requests. Rendering must not write files; opening or revealing a file requires an explicit user action.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Transcript](transcript.md) — assistant message container and text selection.
- [Quick Search](../sidebar/quick-search.md) — shared sidebar selection operation.
- [Side questions](../side-questions.md) — the inline and inspector answer surfaces.
- [Conversation model](../../system/conversation-model.md) — assistant finality and elision.
- [Visual design](../visual-design.md) — light/dark media canvas colors and no-recoloring rule.
- [Invariants](../../invariants.md) — cross-cutting safety invariants index.
