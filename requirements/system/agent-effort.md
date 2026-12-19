# Agent effort

Per-session effort tier model, defaults, provenance, same-session bot conversion, wire prefixing, and automatic thinking-level synchronization.

| | |
|---|---|
| Parent | [System architecture](../system.md) |
| Subpages | None |
| Code | `FleetCore`: `AgentEffort`, `FleetViewModel` |

## 1. Purpose and boundaries

- Owns: the three effort tiers, default assignment by list kind, persistence and provenance rules, plain-to-bot same-session conversion, wire `[agent-effort: <tier>]` prefixing, thinking-level mapping and deferral, and new-session initialization.
- Does not own: the status-line Agent Effort menu UI and icons → [Status line](../ui/status-line.md).
- Does not own: stripping the leading effort line from transcript bubbles → [Conversation model](conversation-model.md).
- Does not own: full `state.json` file format and write mechanics → [Persistence](persistence.md).
- Does not own: manual thinking-level switches → [Session controls](session-controls.md).
- Does not own: general send pipeline and pending bubble lifecycle → [Sending](sending.md).

## 2. Model

### Tiers and thinking-level mapping

| Tier | Wire value | Default for | Thinking-level preference order | Fallback if none match |
|---|---|---|---|---|
| Interactive | `interactive` | Plain Sessions rows (no saved tier) | `off`, `minimal`, `low` | First supported level |
| Balanced | `balanced` | Bot rows across all bot tabs (`B`, `L`, `C`) (no saved tier) | `medium`, `low`, `high`, `minimal`, `off`, `xhigh`, `max` | — |
| Deep | `deep` | None (explicit only) | `high` | Last supported level |

### Persisted keys and provenance

All three keys live in `state.json` ([Persistence](persistence.md)). Provenance and pending fields are optional and default to empty in older state files.

| Key | Keyed by | Holds |
|---|---|---|
| `agentEffortBySession` | Durable session ID (or a live alias before a durable ID is known) | Saved tier (`interactive`, `balanced`, `deep`) |
| `agentEffortOrigins` | Same key | Which `Interactive` tiers were saved automatically, and which entries are keyed by a live alias. A legacy saved tier without provenance is never assumed to be an automatic default. |
| `pendingBalancedSessionIDs` | Durable session ID | Sessions promoted from an untouched plain default to `Balanced` whose mapped thinking-level write is still pending |

Neither provenance nor pending markers follow a bot name or a rebirth.

## 3. States and transitions

### Plain-to-bot same-session conversion

| Prior session state | On exact durable bot match | Pending conversion write? |
|---|---|---|
| Unset plain row observed on the same session | Promotes to `Balanced` | Yes — records durable ID in `pendingBalancedSessionIDs` |
| Proven automatic `Interactive` default | Promotes to `Balanced` | Yes — records durable ID in `pendingBalancedSessionIDs` |
| Explicit tier selection (including explicit `Interactive`) | Unchanged | No |
| Legacy saved tier with unknown provenance | Unchanged | No |

A manual thinking-level change made *before* conversion is not a tier choice and does not block promotion.

### Pending conversion write lifecycle

| State | Entered when | Does | Leaves when |
|---|---|---|---|
| Pending | Exact durable bot match promotes an untouched plain default | Waits for the next main send (including after an offline wake) | First main send with confirmed selectable levels applies `set_thinking_level` before `prompt` (→ Cleared); user picks an explicit tier or makes a manual thinking change after conversion (→ Cleared) |
| Deferred on send | Main send runs while selectable levels are not confirmed | Dispatches `prompt` without writing a thinking level | Stays Pending for a later send |
| Failed on send | Supported `set_thinking_level` write is refused | Aborts dispatch and uses normal send failure/retry behavior | Stays Pending |
| Cleared | Conversion write succeeds, or explicit tier / post-conversion manual thinking override occurs | Removes durable ID from `pendingBalancedSessionIDs`; never applies conversion update again | Terminal for this session |

## 4. Interactions and contracts

### Wire prefixing

- Ordinary non-slash main prompts — typed prompts, voice transcripts, quick replies, and confirmed
  Rebirth requests ([Sending](sending.md)) — carry one leading
  `[agent-effort: interactive|balanced|deep]` line on the wire; this is the sole wire-prefix rule.
- Slash commands, prompts that already start with a valid effort line, and side questions ([Side questions](side-questions.md)) are sent without adding a prefix.
- Sending never uses `append_custom_message`.
- A successful plain-session send stores `Interactive` as an automatic default only if no tier was previously saved.

### Automatic thinking-level synchronization

- Changing Agent Effort on an online session sends `set_thinking_level` only, then refreshes the roster on success. It never switches models.
- Automatic writes require explicit supported levels from the attach snapshot or model catalog; a reasoning flag alone is not enough.
- **Unambiguous catalog lookup**: use the exact `provider` + `id` pair when the roster row reports a provider; otherwise require exactly one catalog entry matching that bare `id`. A bare `id` served by multiple providers never guesses one and defers to the attach snapshot.
- Empty and single-level sets cause no write.
- **Deferral**: if an online row is still attaching without confirmed thinking levels (or has an ambiguous bare model ID), defer the latest effort change until its attach snapshot reports selectable levels, unless the user switches away or sets a manual thinking level first.
- **Send-time rule**: sending normally leaves thinking unchanged, except to apply a pending same-session bot conversion via `set_thinking_level` before `prompt` on the confirmed live target and its current model. It rechecks session identity, model, and pending intent after waits. An explicit write waits for any already-issued conversion write to the same live session. Side questions never run this update.
- **Manual override**: the thinking picker ([Session controls](session-controls.md)) overrides the thinking level without changing the saved Agent Effort tier.

### Provisional alias rekeying

- On confirmation of a provisional Sessions row, its tier and provenance move to the durable key without replacing an explicit or legacy tier already stored there.
- If the first durable row is already a bot, a live alias links only by the same daemon live identity.
- A legacy alias without provenance may move to an empty durable key when the raw roster uniquely links those IDs to a bot with no rebirth evidence; this move does not grant automatic provenance.

### New plain session initialization

- A new plain session starts with `Interactive` saved as an automatic default ([Session lifecycle](session-lifecycle.md)).
- Because `set_thinking_level` also updates the daemon's global default, creating a plain session best-effort applies the mapped `Interactive` level if it detects an inherited thinking-level mismatch and explicit supported levels are available.
- If a model switch invalidates those levels during initialization, skip the automatic write. Skipping or failing the write never fails session creation.

## 5. Edge cases and invariants

- **Never switches models**: Agent Effort changes only adjust thinking level via `set_thinking_level`; they never call `set_model`.
- **No daemon-side atomic check-and-write**: because the daemon has no atomic model-check-and-write operation, the app rechecks session identity, model, and pending intent after async waits and invalidates stale catalog results after a model switch ([Session controls](session-controls.md)).
- **Rebirth boundary (shipped)**: session Effort and provenance stay with their original session; rebirth starts with the new-bot default (`Balanced`) unless Target T4 is implemented.
- **Side-question isolation**: side questions never add an effort prefix and never trigger pending conversion writes.

## 6. Unshipped approved targets

**Target T4 (not shipped).** Persist an explicit bot Agent Effort selection as a separate preference keyed by bot identity ([Identity](identity.md)), carrying it across verified rebirth and rename. Reapply that explicit tier on the verified replacement session when it first reports its supported levels (using the replacement session's own model capabilities), or resolve it before dispatch on a main send if still pending under the same supported-level and identity checks. Do not carry an automatic default, a legacy tier with unknown provenance, an old model's thinking level, or a pending conversion write to the replacement session; if the bot has no explicit preference, use the new-bot default (`Balanced`). Listed in [targets](../targets.md).

## 7. Related components

- [Status line](../ui/status-line.md) — renders the Agent Effort menu.
- [Sending](sending.md) — attaches the wire prefix and runs send-time conversion writes.
- [Conversation model](conversation-model.md) — strips one leading effort line from transcript bubbles and stores its tier as metadata.
- [Session controls](session-controls.md) — manual thinking picker and catalog invalidation on model switch.
- [Identity](identity.md) — durable IDs, provisional rekey, and rebirth detection.
- [Persistence](persistence.md) — `state.json` storage for effort keys.
