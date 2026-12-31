# Agent control

## 1. Purpose and boundaries

The app can expose read-only UI state to a local command-line client. This is a view of the
running app, not a second daemon interface. It cannot navigate, change a row, grant permission,
or send a message. It is not a network service or a security boundary between same-user processes.

## 2. Model

| Element | Owner |
|---|---|
| Socket, HTTP admission, read snapshots | `FleetCore/Control/` |
| Server lifetime, build stamp, frontmost and dialog facts | `PrimeFleet` app runtime |
| CLI | `scripts/fleetctl`, Python 3.9 or later, standard library only |
| Enable key | `agentControlEnabled` in the app's preferences, default off |
| Server path | nonempty `PRIME_FLEET_CONTROL_SOCKET`, else `control.sock` beside the instance's [state file](platform.md#runtime-paths-and-overrides) |

## 3. States and transitions

- At startup the real app starts the server only when enabled. If the key is unset or false, the
  app does not create a socket or lease. Demo instances always serve. Start failure does not stop
  the app; the control endpoint stays unavailable.
- The server holds a private advisory lease file (`<socket>.lock`) for the whole listener lifetime.
  It will not displace another listener. A socket is stale only when a newly acquired matching
  lease proves its filesystem identity and a bounded connection probe is refused. A busy lease,
  unknown socket, unrelated or replaced file, or ambiguous probe is not permission to unlink.
- On normal quit, the runtime stops the server and removes its own socket path. The private lease
  file is retained so two starts cannot lock different inodes for the same path.

## 4. Interactions and contracts

The client and server use HTTP/1.1 and JSON over a Unix domain socket, not TCP. Use the script
as `fleetctl status`, `fleetctl rows [--tab TAB]`, or `fleetctl conversation [--last N]`.
The CLI resolves the same override, then `control.sock` beside `PRIME_FLEET_STATE`, then the
real app's default socket path. That default uses the effective user's macOS home directory,
not `$HOME` or `CFFIXED_USER_HOME`. For demo use set either path override explicitly; the CLI
does not use `PRIME_FLEET_ROOT` to infer an instance. Both programs validate the raw, nonempty control
or state override as an absolute path, with no NUL, empty, `.` or `..` components. There is no
tilde expansion, percent decoding, or path normalization. The socket path must fit in 103 UTF-8 bytes.

| Request | Response |
|---|---|
| `GET /v1/status` | `apiVersion` (1), `mode` (`real`/`demo`), `pid`, `buildCommit` (full hash or null), `permission` (`state`: `readOnly`/`demo`, `expiresAt`: null), `visibleTab`, nullable `selection`, `tabCounts` (`attention`, `running`, `total` per tab), nullable `rosterFailure` and `openDialog`, `notices`, `frontmost` |
| `GET /v1/rows[?tab=TAB]` | `visibleTab` and active `rows` in sidebar order, by tab (`bots`, `sessions`, `longRunning`, `cron`; all in this order if omitted). Each row has presentation `tab`, native `kind`, `section` (`staff`, `pinned`, `sessions`, or `recent`), `key`, `name`, `sessionId`, `online`, `working`, `unread`, `selected` (within that tab), `shownInBots`, `actions` |
| `GET /v1/conversation[?last=N]` | The selected root: nullable `selection`, `viewingSubagent`, `connectionState`, `source` (`none`/`saved`/`live`), `working`, nullable `rebirth` and `continueState`, `draftLength`, `items` (chronological tail, each with `kind`, `text`, `truncated`) |

A selection contains `tab`, `kind`, `key`, and `sessionId`. A projected row keeps its native
kind and identity, so a caller counting bots should count each native row once. `working` is
root work; it is not a copy of the sidebar tint, which also considers descendants.
`actions` is null (unknown, not an empty menu); the read-only surface does not resolve menu actions.

`last` is a non-negative decimal count (default 20, capped at 100). Reads use the already loaded
root projection even when a child is on screen; local voice clips merged only by the UI are not
included. Each text field in an item is limited to 4,000 characters. Activity groups are one-line
summaries; no tool arguments or outputs, draft text, pending messages, or audio paths are returned.
An unselected instance returns null selection and no conversation items. Notice codes are
`lifecycle`, `botLink`, `childView`, `send`, `rebirth`, and `savedTranscriptRefresh`. Turn error
items use static summaries; daemon and UI diagnostic text is not returned.

Success is 200. Bad HTTP or invalid query is 400, missing route 404, unsupported method 405,
read deadline 408, and oversized framing or body declaration 413. The CLI prints JSON on success
and reports errors on stderr with a nonzero exit status. Error messages do not echo response
text; for an unexpected HTTP status they include only the numeric code.

## 5. Edge cases and invariants

- The app creates a socket only in a directory where untrusted UIDs cannot change entries or
  replace path components. Root or app-UID ownership, safe modes and no granting ACLs are
  required. A sticky shared ancestor is permitted only above a trusted child. Standard macOS
  `/tmp` and `/var` aliases are allowed; other symlink components are not. The lease accepts an
  empty file or an exact versioned identity record and is held in the same verified directory.
  The app binds in a private staging directory under `/private/tmp` and publishes only the
  newly bound socket into the verified destination without overwriting another file. The
  destination must be on the same volume as `/private/tmp`; a cross-volume override fails
  without starting the endpoint. If the app cannot verify the staged socket's identity after
  binding (for example, because of a filesystem I/O error), it leaves that private entry alone
  rather than deleting an unverified file.
- The socket mode is `0600`. Admit only a peer with the app's effective UID. Limit to eight
  active connections, one request per connection, 16 KiB headers, at most 64 KiB declared body,
  and a 5-second total read deadline. Inputs require CRLF-framed HTTP/1.1 origin-form with a
  single valid Host, no Transfer-Encoding, and at most one decimal Content-Length. GET accepts
  no positive body length. Later requests on the same connection do not run.
- Reads never refresh, select, mark a row seen, wake, attach, or write state; all socket I/O and
  serialization stay off the main actor. The main actor samples state from the live view model.
- A sandboxed test rig needs Unix socket bind, inbound, and outbound access for the configured path.
  Use a fresh isolated state and socket when testing a packaged demo instance.

## 6. Unshipped approved targets

None.

## 7. Related components

- [Platform](platform.md) — paths and real/demo startup.
- [Sidebar](../ui/sidebar.md) and [rows](../ui/sidebar/rows.md) — row presentation and menu rules.
- [Roster](roster.md) and [conversation model](conversation-model.md) — data projections the reads use.
