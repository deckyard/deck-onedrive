<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Errors and limits

## OneDriveError

Every error of kind `"onedrive"` is a `onedrive.OneDriveError`:

| Field | Meaning |
|---|---|
| `status` | the HTTP status; 0 for a local check or a malformed reply |
| `code` | Graph's `error.code`: `itemNotFound`, `nameAlreadyExists`, `accessDenied`, `activityLimitReached`, ... |
| `requestId` | the `request-id` header (or the body's `innerError`), for Microsoft™ support |
| `retryAfter` | the wait the service asked for, in ms (`Retry-After`); 0 when none |

```jennifer
try {
    onedrive.mkdir($c, "/", "Projects");
} catch (e) {
    if ($e.kind == onedrive.ERROR_KIND and $e.code == "nameAlreadyExists") {
        io.printf("already there\n");
    } else {
        throw $e;
    }
}
```

Messages name the request and the reply, never a pre-authenticated URL
(which carries a credential):

```text
onedrive: GET /me/drive/items/A1/content: HTTP 404: itemNotFound: Item not found
onedrive: PUT upload session: HTTP 503: serviceNotAvailable
onedrive: not a valid OneDrive name: "a:b" (...)
```

A helper that receives a caught deck error takes `onedrive.OneDriveError`,
not `Error`.

## Kinds passed through

| Kind | When |
|---|---|
| `"limit"` | a JSON reply over `replyLimit`, a download over `maxBytes`, a listing past `maxPages`, a JSON document past the decoder's caps |
| `"timeout"` | a request idle past `timeoutMs`; `waitCopy` past its deadline |
| `"closed"` | a reply cut short |
| `"net"` | `net.NetError`: refused, reset, unreachable, DNS, TLS |
| `"oauth"` | `oauth.OAuthError`: the token endpoint refused a refresh or the client credentials |
| `"fs"` | a local file could not be read or written |
| `"cancelled"` | the task was cancelled |

## Throttling and retries

A request answered 429 or 503 is sent again, waiting the `Retry-After`
seconds the service names, else `backoffMs` (1 s) doubled per retry, at
most 30 s. It gives up after `maxAttempts` attempts (4) or when the next
wait would pass `retryDeadlineMs` (2 minutes) since the first attempt, and
throws the last refusal with `retryAfter` set. Other statuses are not
retried. An upload fragment has its own retry (see
[Uploads and downloads](uploads.md)).

## Limits

| Option or constant | Default | Bounds |
|---|---|---|
| `Options.replyLimit` / `REPLY_LIMIT` | 4 MiB | each JSON reply |
| `Options.maxPages` / `MAX_PAGES` | 1000 | pages of one listing, search or delta round |
| `Options.timeoutMs` | 30 s | each read or write of a request |
| `Options.maxAttempts` / `MAX_ATTEMPTS` | 4 | attempts of a throttled request or a failing fragment |
| `Options.retryDeadlineMs` / `RETRY_DEADLINE_MS` | 2 min | retries of one request |
| `DownloadOptions.maxBytes` / `DOWNLOAD_LIMIT` | 1 GiB | one download |
| `WaitOptions.deadlineMs` / `COPY_DEADLINE_MS` | 5 min | `waitCopy` |

0 is the default everywhere; `math.MAX_INT` lifts a cap.

## Credentials

The token goes only to the client's Graph URL, which must be https (plain
`http://` only to this machine), checked again at each request; next and
delta links must stay under it. Download, upload session and copy monitor
URLs are pre-authenticated and get no Authorization header.
