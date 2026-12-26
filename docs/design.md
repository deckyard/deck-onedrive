# Design

## Scope

OneDrive™ (personal and business) and SharePoint™ document libraries through
the drive API of Microsoft Graph™ v1.0: items, folders, move, rename, copy,
delete, search, downloads, uploads, delta, sharing and versions. Sign-in is
OAuth2 through the interpreter's `oauth` module: the device code flow for
users and the client credentials grant for applications. Out of scope:
the authorization code flow (usable through `oauth.authorize` and
`onedrive.client`), certificate credentials, lists and list items, thumbnails,
check-in and check-out, ranged downloads, `$select` / `$expand` and batch
requests. `call` reaches the rest of Graph with the client's token.

## Decisions

- **One module, value client, shared token.** `Client` is a value like every
  deck client, but a refreshed token must outlive the call that refreshed
  it. The token lives in a `kv.Store` the client carries: copies, spawned
  tasks and the module boundary share it, so one refresh serves them all.
  With a token file, each refresh is also written there with `oauth.save`.
- **References are strings.** A path starts with `/`, an id never does, so
  one parameter covers both and every function exists once. Paths are
  addressed as `<drive>/root:/a/b` (with `:` before a suffix such as
  `/children`), each segment percent-encoded; ids are used as they are and
  must therefore be one safe URL segment.
- **Checked before sending.** Names follow OneDrive's documented rules
  (forbidden characters, leading and trailing spaces, reserved names, `~$`,
  `_vti_`, 255 characters, 400 for a path). The trailing-period rule and
  reserved names with an extension (`CON.txt`) are not refused: the rules
  differ between personal and business drives, and the service refuses
  what remains.
- **Simple upload limit: 4 MiB.** Graph's documentation has long given
  4 MB for a single PUT; newer revisions name 250 MB. The deck keeps 4 MiB,
  which every revision and drive type accepts, and sends anything larger
  through an upload session, which also survives a dropped connection.
- **Upload sessions.** Fragments are a multiple of 320 KiB (Graph's
  requirement), 10 MiB by default, at most 60 MiB (Graph's per-request
  limit). The next fragment always starts at the first range the service
  expects, so a lost reply or a fragment the service already has costs one
  resend, never corruption. A failed fragment (429, 5xx, 416, a transport
  error) is followed by a status request and resent, within the attempt
  budget; a 202 that asks for the same range again counts as a failure, and a
  `Retry-After` past the retry deadline ends the upload. `uploadWith` cancels
  the session when it gives up.
- **Pre-authenticated URLs get no token.** The download URL a `/content`
  request redirects to, an upload session's URL and a copy's monitor URL
  carry their own credential. The deck follows the download redirect itself
  (`http.openStream` does not follow redirects), without the Authorization
  header, and refuses a second redirect. These URLs never appear in error
  messages.
- **Streamed downloads, atomic files.** A download is streamed into an
  owner-only temporary file beside the destination, synced, then renamed
  over it; any failure removes the temporary file. `downloadBytes` reads
  the same stream into memory instead, under a smaller default cap
  (`BYTES_LIMIT`, 64 MiB, as other storage decks' in-memory reads), since
  the whole body is held at once. Large uploads have no in-memory form.
- **Retries.** 429 and 503 are retried for every request: they mean the
  request was not processed. The wait is the service's `Retry-After`
  (seconds; an HTTP date is ignored), else an exponential backoff from 1 s,
  at most 30 s per wait. A request gives up after 4 attempts or when the
  next wait would pass 2 minutes since the first; the error then carries
  `retryAfter`. Other 5xx are not retried (a POST may have been applied),
  except for an upload fragment, whose state the session reports.
- **Token renewal.** An expired token (by `oauth.isExpired`) is renewed
  before the request; a 401 renews once and repeats the request. A user
  token renews with its refresh token, an application token with the
  client credentials grant.
- **Delta resync.** A 410 restarts the round once, from the `Location`
  Graph sends or from the drive's first delta, and sets `Delta.reset` so
  the caller knows the items are the whole drive. Graph's resync codes
  (`resyncChangesApplyDifferences`, `resyncChangesUploadDifferences`) both
  lead to a full listing; telling them apart is left to the caller's
  reconciliation.
- **Copy monitor.** A 202 or 200 with a JSON `status`, or a 303 to the new
  item, are understood. `failed` and `deleteFailed` throw.

## Errors

One struct, `OneDriveError` (kind `"onedrive"`), for every error of the
deck's kind: local checks and malformed replies with status 0, refusals with
the HTTP status, Graph's `error.code`, the `request-id` (header first, then
the body's `innerError`) and `Retry-After` in milliseconds. The generic
kinds pass through: `"limit"`, `"timeout"` and `"closed"` with the request
named in front, `net.NetError` and `"cancelled"` unchanged, `oauth`'s and
`fs`'s errors unchanged.

## Security and limits

- The token goes only to the Graph base URL, https or plain http to
  loopback, checked at every request (the field is exported); next and
  delta links must start with that base URL.
- JSON replies are capped at 4 MiB, listings at 1000 pages, downloads at
  1 GiB by default (64 MiB into memory); each cap is an option.
- Replies are parsed strictly: a missing `id`, a field of the wrong type, a
  page without a `value` list, a delta page with neither link, an upload
  range outside the file are errors, not guesses.
- Strings from the service or the caller are cut and reduced to printable
  ASCII in messages.

## Testing and validation

`src/onedrive_test.j` runs offline against `httpd` fakes on loopback ports:
a fake Graph that also serves the token endpoint, and fake download, upload
and monitor hosts that answer 401 to any request carrying a token. It
covers the device code flow and refresh against the fake token endpoint,
renewal after a 401, the client credentials grant, paging and the page cap,
path encoding, the download redirect without the token, the download cap
and cleanup, the in-memory download (redirect, pieces, cap), simple uploads, upload sessions (fragment sizes and ranges,
resume after a failed fragment, cancel), the copy monitor, delta with 410
resets, sharing, versions, throttling (retry and both ways of giving up),
the fields of every refusal, the reply cap, and input checks. The deck has
not been run against the live service.

## Known limitations and open questions

- Behaviour taken from Graph's documentation without a live check:
  `parentReference.path` is used as sent (not percent-decoded) to build
  `Item.path`; the copy monitor's 303 form; the 410 `Location` header on
  delta; whether `createLink` with `password` is accepted on business
  drives.
- When the reply to the last fragment is lost, the finished session answers
  the status request with 404 and the upload is reported as failed, although
  the file is there.
- Downloads of a range, and uploads from memory above 4 MiB, are not
  offered.
- A 503 without `Retry-After` from a load balancer is retried like
  throttling.

## Dependencies on the interpreter

Jennifer 0.29.0: `http.openStream` / `readStream` / `closeStream`,
`net.TLSOptions` in `http.Options` and `oauth.Config`,
`oauth`'s device flow, refresh, `save` / `load`, `kv` stores, declared return
types. The default binary only (`net`).
