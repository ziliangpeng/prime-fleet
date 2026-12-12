# Approved unshipped targets

Index of approved requirements that are not yet implemented. Each target's rule text lives only in
Section 6 of its owning page(s); when a target ships, move its rule into Sections 1–5 of the owning
page and delete its row here in the same PR.

| ID | Summary | Owning and referencing §6 pages |
|---|---|---|
| T1 | Distinguish a reliably reported child task result from worker liveness; never infer completion from idleness or unload. | [system/subagents.md](system/subagents.md), [ui/inspector/subagent-tree.md](ui/inspector/subagent-tree.md), [ui/status-line.md](ui/status-line.md) |
| T2 | Mark unread only for a completed assistant reply; mark seen only when displayed while the app is in the foreground. | [system/roster.md](system/roster.md), [ui/sidebar/rows.md](ui/sidebar/rows.md) |
| T3 | Do not automatically prune saved main-conversation voice clips, even when an older state file has a count cap. | [system/voice.md](system/voice.md) |
| T4 | Persist an explicit bot Agent Effort preference by bot identity and carry it across verified rebirth and rename, not automatic defaults or pending writes. | [system/agent-effort.md](system/agent-effort.md), [system/identity.md](system/identity.md), [system/sending.md](system/sending.md), [ui/status-line.md](ui/status-line.md) |
| T5a | Require confirmation before archiving a session while the root or a descendant is working. | [system/session-lifecycle.md](system/session-lifecycle.md), [ui/sidebar/lifecycle-actions.md](ui/sidebar/lifecycle-actions.md) |
| T5b | Exclude retired and superseded bot roots from ordinary Sessions by durable session ID and provide a separate visible bot-history entry. | [system/roster.md](system/roster.md), [ui/sidebar.md](ui/sidebar.md), [ui/sidebar/rows.md](ui/sidebar/rows.md), [ui/sidebar/lifecycle-actions.md](ui/sidebar/lifecycle-actions.md), [system/voice.md](system/voice.md) |
