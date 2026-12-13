<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# @deckyard/onedrive

OneDrive™ and SharePoint™ document libraries through the drive API of
Microsoft Graph™ v1.0 (`https://graph.microsoft.com/v1.0`). Typed functions
cover the drive, items by path or id (metadata, children, folders, rename,
move, copy, delete, search), downloads streamed to a file or read into memory, uploads (a single
PUT up to 4 MiB, a resumable upload session above), delta sync, sharing
links, permissions and invitations, and file versions. `call` reaches any
other Graph endpoint with the client's token.

Sign-in uses the interpreter's `oauth` module; the deck has no `[decks]`
dependency. See [Connecting](connecting.md).

## Conventions

Snippets assume these imports and the `use` lines of the builtins they call
(`io`, `os`, `fs`):

```jennifer
use io;
use os;

import "oauth.j" as oauth;
import "@deckyard/onedrive/" as onedrive;

def cfg as oauth.Config init onedrive.config("common", os.getEnv("ONEDRIVE_CLIENT_ID"), "");
def c as onedrive.Client init onedrive.fromTokenFile($cfg, "onedrive-token.json");
```

A `Client` is a value: the `with*` functions return a changed copy, so
assign the result back. Its token lives in a shared store, so a refresh made
through one copy is seen by every copy.

An item reference is a **path** in the drive when it starts with `/`
(`/Documents/a.txt`, `/` for the root) and an **item id** otherwise. Paths
are checked against OneDrive's naming rules and percent-encoded segment by
segment; ids must be one URL segment. Times are ISO 8601 strings, as Graph
sends them.

## Errors

Every failure is a `onedrive.OneDriveError` (kind `"onedrive"`) with the
HTTP `status`, Graph's error `code`, the `requestId` and the `retryAfter`
the service asked for, except the generic kinds, which pass through: a
reached cap is `"limit"`, a deadline `"timeout"`, a reply cut short
`"closed"`, a network failure `net.NetError` (kind `"net"`), a token
endpoint's refusal `oauth.OAuthError` (kind `"oauth"`). See
[Errors and limits](errors.md).

## Requirements

Jennifer 0.29.0 or newer, the default `jennifer` binary (not
`jennifer-tiny`), and the `net` capability.

## Trademarks

Microsoft™, Microsoft Graph™, Microsoft Entra™, OneDrive™ and SharePoint™ are
trademarks of Microsoft Corporation. Other product and company names may be
trademarks of their respective owners. They are used only to identify the
products this deck works with. This deck is an independent project, not
affiliated with, sponsored or endorsed by Microsoft Corporation.
