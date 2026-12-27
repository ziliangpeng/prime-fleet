# Visual design

Color palette, status color language, sidebar tint and motion rules, media canvas colors, feature accents, appearance support, and app icon for the single Prime Fleet interface.

| | |
|---|---|
| Parent | [UI architecture](../ui.md) |
| Subpages | None |
| Code | `PrimeFleet`: `QuietInstrumentPalette`, `AdaptiveColor`, `SidebarRowTintBackground` |

## 1. Purpose and boundaries

- Owns: serene neutral palette and tone, status color semantics across sidebar and subagent UI, sidebar row tint adaptation/crossfade/hover/selection styling, media canvas colors, BTW slate-teal accent vs composer iris accent, light/dark code-defined palette rule, and app icon design.
- Does not own: single-interface rule (no skins or interface switcher) → [UI architecture](../ui.md).
- Does not own: sidebar row state precedence table → [Rows](sidebar/rows.md).
- Does not own: media sizing bounds (420 pt max height, no raster upscaling) → [Markdown and media](conversation/markdown-and-media.md).
- Does not own: activity trace two-level disclosure mechanics → [Activity trace](conversation/activity-trace.md).

## 2. Model

| Element | Visual rule |
|---|---|
| Overall tone | Serene neutral design: quiet by default, loud only on a state change |
| Surfaces and structure | Stone surfaces over charcoal, hairline separators, monochrome header with understated metadata |
| Primary accent | Calm iris-indigo accent with a whisper-soft pinned wash; normal composer keeps the iris accent |
| User bubbles | Neutral stone bubbles with primary text |
| Status colors | Calm green, amber, and red status colors |
| Subagent status dots | Solid green = actively running only, nothing else; solid red = reported failure only; hollow/dim neutral = idle or unloaded |
| BTW feature accent | Slate-teal: `#0D9488` (light mode) and `#2DD4BF` (dark mode); inactive `/btw` toggle stays muted |
| Media canvas | White in light mode, warm off-white in dark mode, without recoloring the rendered diagram or image |
| Activity trace tokens | Hover and keyboard focus reuse the interface's existing palette tokens |
| Appearance | Light and dark appearance both supported; palette is defined in code with no asset catalogs |
| App icon | Compute-grid design |

## 3. States and transitions

| State | Entered when | Shows / does | Leaves when |
|---|---|---|---|
| Sidebar row tint transition | Row status changes (running, unread, idle) | Adapts to light and dark mode and crossfades over `0.25 s` | Transition settles |
| Unselected hovered row | Pointer hovers an unselected sidebar row | Strengthens the row's status tint, or applies a neutral hover wash when no status tint applies | Pointer leaves or row is selected |
| Unselected pinned row with status tint | Pinned row is unselected and has a running or unread status tint | Status tint overlays the resting whisper-soft pinned wash | Row is selected or returns to idle read |
| Selected running row | Running row is selected in sidebar | Combines green over the sidebar ground with a `1 pt` inset accent outline | Row deselected or stops running |

## 4. Interactions and contracts

None.

## 5. Edge cases and invariants

- **No running tint from idle workers**: idle loaded workers never give their parent a green running sidebar tint ([Rows](sidebar/rows.md)).
- **No image recoloring**: inline SVG diagrams and local images are placed on the light/dark media canvas without recoloring the media itself ([Markdown and media](conversation/markdown-and-media.md)).
- **Code-only palette**: light and dark colors are defined directly in code (`AdaptiveColor` / palette types), with no asset catalogs.
- **Sidebar contrast (WCAG AA)**: sidebar secondary text — section headers, idle relative times, empty-state and recovery-footer labels — and the offline status ring meet WCAG AA contrast against the sidebar ground in light and dark appearances: at least `4.5:1` for text and `3:1` for non-text indicators, using the ink-2 grey over the sidebar stone surface ([Rows](sidebar/rows.md)).

## 6. Unshipped approved targets

None.

## 7. Related components

- [UI architecture](../ui.md) — single Prime Fleet interface rule.
- [Rows](sidebar/rows.md) — sidebar row states and tint precedence.
- [Subagent tree](inspector/subagent-tree.md) — subagent status dot display.
- [Markdown and media](conversation/markdown-and-media.md) — media sizing and passive-media rules.
- [Side questions](side-questions.md) — BTW card teal left rule and toggle button.
- [Activity trace](conversation/activity-trace.md) — trace hover and focus tokens.
