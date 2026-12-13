<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# onedrive cheatsheet

Every export of `@deckyard/onedrive`. Guides are listed in
[the introduction](index.md).

```jennifer
import "oauth.j" as oauth;
import "@deckyard/onedrive/" as onedrive;
```

Every function that sends a request throws a `OneDriveError` (kind
`"onedrive"`) when it fails, and passes the generic kinds on: `"limit"`,
`"timeout"`, `"closed"`, `"net"` (`net.NetError`), `"oauth"`
(`oauth.OAuthError`, a refused token refresh), `"fs"`, `"cancelled"`. A
`ref` is a path in the drive when it starts with `/` (`/` for the root), an
item id otherwise.

## Constants

| Constant | Value | Meaning |
|---|---|---|
| `ERROR_KIND` | `"onedrive"` | the `kind` of every error the deck throws |
| `GRAPH_URL` | `"https://graph.microsoft.com/v1.0"` | Microsoft Graph™ v1.0 |
| `LOGIN_URL` | `"https://login.microsoftonline.com"` | the identity platform |
| `SCOPE_FILES` | `"Files.ReadWrite offline_access"` | the user's own drive, with a refresh token |
| `SCOPE_FILES_ALL` | `"Files.ReadWrite.All offline_access"` | every file the user can reach |
| `SCOPE_APP` | `"https://graph.microsoft.com/.default"` | the application's granted permissions |
| `SIMPLE_UPLOAD_LIMIT` | `4194304` | the largest single-PUT upload (4 MiB) |
| `FRAGMENT_UNIT` | `327680` | fragments are a multiple of this (320 KiB) |
| `MAX_FRAGMENT` | `62914560` | the largest fragment (60 MiB) |
| `DEFAULT_FRAGMENT` | `10485760` | the fragment size for 0 (10 MiB) |
| `REPLY_LIMIT` | `4194304` | the largest JSON reply for 0 (4 MiB) |
| `DOWNLOAD_LIMIT` | `1073741824` | the largest download for 0 (1 GiB) |
| `BYTES_LIMIT` | `67108864` | the largest in-memory download for 0 (64 MiB) |
| `MAX_PAGES` | `1000` | pages of one listing for 0 |
| `MAX_ATTEMPTS` | `4` | attempts of a throttled request for 0 |
| `RETRY_DEADLINE_MS` | `120000` | how long retries of one request may take for 0 |
| `BACKOFF_MS` | `1000` | the first wait without `Retry-After` for 0 |
| `COPY_DEADLINE_MS` | `300000` | how long `waitCopy` waits for 0 |
| `COPY_INTERVAL_MS` | `1000` | the pause between copy polls for 0 |
| `CONFLICTS` | `["fail", "replace", "rename"]` | the values of `UploadOptions.conflict` besides "" |
| `MAX_NAME` | `255` | the longest item name |
| `MAX_PATH` | `400` | the longest item path |

## Types

A literal of a deck struct names every field, so build the options structs
from a zero value: `def o as onedrive.UploadOptions;` then set fields.

### `OneDriveError`

| Field | Meaning |
|---|---|
| `kind as string` | always `"onedrive"` |
| `message as string` | `onedrive: <request>: HTTP <status>: <code>: <reason>`, or what went wrong |
| `status as int` | the HTTP status; 0 when not a refused request |
| `code as string` | Graph's `error.code`; "" when none |
| `requestId as string` | the `request-id`; "" when none |
| `retryAfter as int` | ms the service asked to wait; 0 when none |

### `Options`

| Field | Meaning |
|---|---|
| `timeoutMs as int` | idle timeout of each request; 0 for 30 s |
| `replyLimit as int` | the largest JSON reply; 0 for `REPLY_LIMIT` |
| `maxPages as int` | pages of one listing; 0 for `MAX_PAGES` |
| `maxAttempts as int` | attempts of a throttled request or failing fragment; 0 for `MAX_ATTEMPTS`, 1 for none |
| `retryDeadlineMs as int` | retries of one request; 0 for `RETRY_DEADLINE_MS` |
| `backoffMs as int` | the first wait without `Retry-After`; 0 for `BACKOFF_MS` |
| `tlsOptions as net.TLSOptions` | certificate checking |

### `Client`

| Field | Meaning |
|---|---|
| `graphUrl as string` | the Graph base URL |
| `drive as string` | the drive route; "" until an application client picks one |
| `config as oauth.Config` | the OAuth2 settings, for renewing the token |
| `appOnly as bool` | the token comes from the client credentials grant |
| `tokens as kv.Store` | the current token, shared by copies |
| `tokenFile as string` | where a refreshed token is saved; "" for nowhere |
| `options as Options` | timeouts, caps, retries |

Build a `Client` with `client`, `fromTokenFile` or `appClient` and the
`with*` functions, not a literal.

### `Drive`

| Field | Meaning |
|---|---|
| `id as string` | the drive id |
| `driveType as string` | `personal`, `business` or `documentLibrary` |
| `owner as string` | the owner's display name |
| `quotaTotal as int` | bytes in all |
| `quotaUsed as int` | bytes used |
| `quotaRemaining as int` | bytes left |
| `quotaState as string` | `normal`, `nearing`, `critical` or `exceeded` |

### `Item`

| Field | Meaning |
|---|---|
| `id as string` | the item id |
| `name as string` | the name; "" for a nameless deleted item in a delta |
| `path as string` | the path in the drive; "" when Graph reports no parent path |
| `size as int` | bytes |
| `isFolder as bool` | a folder |
| `childCount as int` | a folder's children |
| `mimeType as string` | a file's media type |
| `eTag as string` | the item's entity tag |
| `cTag as string` | the content's entity tag |
| `created as string` | ISO 8601 |
| `modified as string` | ISO 8601 |
| `webUrl as string` | where it opens in a browser |
| `driveId as string` | its drive |
| `parentId as string` | its folder; "" for the root |
| `quickXorHash as string` | QuickXorHash (base64) |
| `sha1Hash as string` | SHA-1 (hex), personal drives |
| `sha256Hash as string` | SHA-256 (hex), when given |
| `deleted as bool` | reported deleted by a delta |

### `Delta`

| Field | Meaning |
|---|---|
| `items as list of Item` | the changed and deleted items |
| `deltaLink as string` | where the next round starts |
| `reset as bool` | the old link was refused (410) and the round started over |

### `UploadSession`

| Field | Meaning |
|---|---|
| `uploadUrl as string` | the pre-authenticated fragment URL |
| `expiration as string` | ISO 8601 |
| `nextRanges as list of string` | the ranges still expected, `start-` or `start-end` |

### `CopyStatus`

| Field | Meaning |
|---|---|
| `status as string` | `notStarted`, `inProgress`, `completed`, `updating`, `waiting` or `deletePending` |
| `percent as float` | 0.0 to 100.0 |
| `resourceId as string` | the new item's id once completed |

### `Permission`

| Field | Meaning |
|---|---|
| `id as string` | the permission id |
| `roles as list of string` | `read`, `write`, `owner`, ... |
| `linkType as string` | `view`, `edit`, `embed`; "" for a grant |
| `linkScope as string` | `anonymous`, `organization`, `users` |
| `linkUrl as string` | the link to share |
| `expiration as string` | ISO 8601; "" for never |
| `grantedTo as string` | the grantee's e-mail address or name; "" for a link |
| `hasPassword as bool` | the link asks for a password |

### `Version`

| Field | Meaning |
|---|---|
| `id as string` | the version id |
| `size as int` | bytes |
| `modified as string` | ISO 8601 |
| `modifiedBy as string` | who wrote it |

### `DownloadOptions`

| Field | Meaning |
|---|---|
| `maxBytes as int` | the largest body; 0 for `DOWNLOAD_LIMIT` (`BYTES_LIMIT` in memory), `math.MAX_INT` for none |

### `UploadOptions`

| Field | Meaning |
|---|---|
| `conflict as string` | `fail` (""), `replace` or `rename` |
| `fragmentBytes as int` | a multiple of `FRAGMENT_UNIT` up to `MAX_FRAGMENT`; 0 for `DEFAULT_FRAGMENT` |
| `useSession as bool` | an upload session for any size |

### `WaitOptions`

| Field | Meaning |
|---|---|
| `deadlineMs as int` | 0 for `COPY_DEADLINE_MS` |
| `intervalMs as int` | 0 for `COPY_INTERVAL_MS` |

### `LinkOptions`

| Field | Meaning |
|---|---|
| `scope as string` | `anonymous`, `organization`, `users`; "" for the tenant's default |
| `expiration as string` | ISO 8601 UTC; "" for never |
| `password as string` | "" for none |

### `InviteOptions`

| Field | Meaning |
|---|---|
| `message as string` | a note in the e-mail; "" for none |
| `expiration as string` | ISO 8601 UTC; "" for never |
| `noSignIn as bool` | no sign-in needed |
| `noNotification as bool` | no e-mail; not with `noSignIn` |

## Connecting

| Function | Returns | Does |
|---|---|---|
| `onedrive.config(tenant, clientId, scope)` | `oauth.Config` | device code settings for a public client; `scope` "" for `SCOPE_FILES` |
| `onedrive.appConfig(tenant, clientId, clientSecret)` | `oauth.Config` | client credentials settings, scope `SCOPE_APP`; refuses a multi-tenant name |
| `onedrive.configAt(loginUrl, tenant, clientId, clientSecret, scope)` | `oauth.Config` | settings for another identity platform |
| `onedrive.client(cfg, token)` | `Client` | a user client on `/me/drive`; refreshes the token |
| `onedrive.fromTokenFile(cfg, path)` | `Client` | `client` with a token from `oauth.save`'s file, saved back on refresh |
| `onedrive.appClient(cfg)` | `Client` | an application client; gets a token now, a new one on expiry; no drive yet |
| `onedrive.withTokenFile(c, path)` | `Client` | save refreshed tokens to `path` |
| `onedrive.withGraphUrl(c, url)` | `Client` | another Graph base URL; https, or http to this machine |
| `onedrive.withOptions(c, options)` | `Client` | timeouts, caps, retries; refuses a negative field |
| `onedrive.withMyDrive(c)` | `Client` | `/me/drive`; not for an application |
| `onedrive.withDrive(c, driveId)` | `Client` | `/drives/<id>` |
| `onedrive.withUserDrive(c, userId)` | `Client` | `/users/<id>/drive` |
| `onedrive.withSiteDrive(c, siteId)` | `Client` | `/sites/<id>/drive` |
| `onedrive.token(c)` | `oauth.Token` | the current token |
| `onedrive.drive(c)` | `Drive` | the drive and its quota |
| `onedrive.call(c, method, route, body)` | `json.Value` | any Graph endpoint; `body` JSON text or "" |

## Items

| Function | Returns | Does |
|---|---|---|
| `onedrive.isValidName(name)` | `bool` | whether OneDrive™ accepts the name |
| `onedrive.item(c, ref)` | `Item` | one item |
| `onedrive.exists(c, ref)` | `bool` | false on 404 `itemNotFound`; other refusals throw |
| `onedrive.children(c, ref)` | `list of Item` | a folder's items, every page |
| `onedrive.mkdir(c, parent, name)` | `Item` | a new folder; a taken name is refused |
| `onedrive.mkdirAll(c, path)` | `Item` | a folder and its missing parents |
| `onedrive.rename(c, ref, name)` | `Item` | rename in place |
| `onedrive.move(c, ref, parent, name)` | `Item` | move to a folder; `name` "" keeps it |
| `onedrive.copy(c, ref, parent, name)` | `string` | start a copy; the monitor URL |
| `onedrive.copyStatus(c, monitorUrl)` | `CopyStatus` | one poll; a failed copy throws |
| `onedrive.waitCopy(c, monitorUrl)` | `string` | wait for the copy; the new item's id |
| `onedrive.waitCopyWith(c, monitorUrl, options)` | `string` | `waitCopy` with a deadline and interval |
| `onedrive.remove(c, ref)` | - | delete to the recycle bin |
| `onedrive.search(c, query)` | `list of Item` | items matching the query, every page |

## Downloads and uploads

| Function | Returns | Does |
|---|---|---|
| `onedrive.download(c, ref, dest)` | `int` | stream a file to `dest`; bytes written |
| `onedrive.downloadWith(c, ref, dest, options)` | `int` | `download` with a size cap |
| `onedrive.downloadBytes(c, ref)` | `bytes` | a file's content in memory |
| `onedrive.downloadBytesWith(c, ref, options)` | `bytes` | `downloadBytes` with a size cap |
| `onedrive.putBytes(c, data, dest)` | `Item` | upload bytes in one PUT, at most `SIMPLE_UPLOAD_LIMIT` |
| `onedrive.putBytesWith(c, data, dest, options)` | `Item` | `putBytes` with a conflict behaviour |
| `onedrive.upload(c, src, dest)` | `Item` | upload a file: one PUT, or a session above 4 MiB |
| `onedrive.uploadWith(c, src, dest, options)` | `Item` | `upload` with options; cancels a failed session |
| `onedrive.createSession(c, dest, options)` | `UploadSession` | open an upload session |
| `onedrive.sessionStatus(c, session)` | `UploadSession` | the ranges still expected |
| `onedrive.resume(c, session, src, options)` | `Item` | send the rest of the file |
| `onedrive.cancelSession(c, session)` | - | drop the session |

## Delta

| Function | Returns | Does |
|---|---|---|
| `onedrive.delta(c, deltaLink)` | `Delta` | changes since the link, "" for everything; starts over on 410 |
| `onedrive.deltaLatest(c)` | `string` | a link for the drive as it is now |

## Sharing

| Function | Returns | Does |
|---|---|---|
| `onedrive.createLink(c, ref, type)` | `Permission` | a `view`, `edit` or `embed` link |
| `onedrive.createLinkWith(c, ref, type, options)` | `Permission` | a link with scope, expiry, password |
| `onedrive.permissions(c, ref)` | `list of Permission` | links and grants |
| `onedrive.deletePermission(c, ref, id)` | - | remove a link or grant |
| `onedrive.invite(c, ref, emails, role)` | `list of Permission` | share with people, `read` or `write` |
| `onedrive.inviteWith(c, ref, emails, role, options)` | `list of Permission` | `invite` with a message, expiry, no sign-in or no e-mail |

## Versions

| Function | Returns | Does |
|---|---|---|
| `onedrive.versions(c, ref)` | `list of Version` | a file's versions |
| `onedrive.downloadVersion(c, ref, versionId, dest)` | `int` | download a version |
| `onedrive.downloadVersionWith(c, ref, versionId, dest, options)` | `int` | with a size cap |
| `onedrive.restoreVersion(c, ref, versionId)` | - | make a version current |
