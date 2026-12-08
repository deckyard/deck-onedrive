# @deckyard/onedrive

[![test](https://github.com/deckyard/deck-onedrive/actions/workflows/test.yml/badge.svg)](https://github.com/deckyard/deck-onedrive/actions/workflows/test.yml)
[![Documentation](https://img.shields.io/badge/docs-github%20pages-blue)](https://deckyard.github.io/deck-onedrive/)
[![release](https://img.shields.io/github/v/release/deckyard/deck-onedrive)](https://github.com/deckyard/deck-onedrive/releases/latest)

OneDrive™ and SharePoint™ document libraries for
[Jennifer](https://jennifer-lang.dev/) programs, through the drive API of
Microsoft Graph™ v1.0: items by path or id, listings, folders, move, rename,
copy, delete, search, streamed downloads, uploads (a single PUT or a
resumable upload session), delta sync, sharing links and invitations, and
file versions. Sign-in is OAuth2 through the interpreter's `oauth` module:
the device code flow for personal and work accounts, with refreshed tokens
saved to a file, or the client credentials grant for an application.

This deck is part of [Deckyard](https://github.com/deckyard), community decks for [Jennifer](https://jennifer-lang.dev/).

**[Documentation](https://deckyard.github.io/deck-onedrive/)**

## Install

```sh
jvc add @deckyard/onedrive
```

This vendors the deck to `vendor/deckyard/onedrive/`. Without `jvc`, unpack the
`src/` subtree of a release archive (`deckyard-onedrive-<version>.tar.gz`) there.

## Usage

Sign in once (the user opens a URL and types a code), then reuse the saved
token:

```jennifer
use io;
use os;

import "oauth.j" as oauth;
import "@deckyard/onedrive/" as onedrive;

def cfg as oauth.Config init onedrive.config("common", os.getEnv("ONEDRIVE_CLIENT_ID"), "");
def auth as oauth.DeviceAuth init oauth.deviceStart($cfg);
io.printf("open %s and enter %s\n", $auth.verificationUri, $auth.userCode);
oauth.save("onedrive-token.json", oauth.deviceWait($cfg, $auth));

def c as onedrive.Client init onedrive.fromTokenFile($cfg, "onedrive-token.json");
onedrive.mkdirAll($c, "/Backups/2026");
def it as onedrive.Item init onedrive.upload($c, "db.sql", "/Backups/2026/db.sql");
onedrive.download($c, $it.id, "db-copy.sql");
for (def e in onedrive.children($c, "/Backups/2026")) {
    io.printf("%s %d\n", $e.name, $e.size);
}
```

## Requirements

Jennifer 0.29.0 or newer, the default `jennifer` binary (not
`jennifer-tiny`), and the `net` capability. An application registered in
Microsoft Entra™ (its client id; a client secret for the application
grant).

## Development

```sh
tools/check-all.sh                   # the full gate, as CI runs it
jennifer test src/onedrive_test.j    # the test overlay (offline: loopback fakes)
tools/check-docs.sh                  # docs against the code
tools/pack.sh dist                   # build the release archive
```

## Licence

LGPL-3.0-only, see [LICENSE](LICENSE). Copyright (C) 2026 mplx &lt;mplx@jennifer-lang.dev&gt;.

`tools/check-headers.sh` checks every source file's SPDX header against
`deck.toml`.

## Trademarks

Microsoft™, Microsoft Graph™, Microsoft Entra™, OneDrive™ and SharePoint™ are
trademarks of Microsoft Corporation. Other product and company names may be
trademarks of their respective owners. They are used only to identify the
products this deck works with. This deck is an independent project, not
affiliated with, sponsored or endorsed by Microsoft Corporation.
