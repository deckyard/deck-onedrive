<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Sharing

## Links

```jennifer
def link as onedrive.Permission init onedrive.createLink($c, "/Documents/plan.pdf", "view");
io.printf("%s\n", $link.linkUrl);

def o as onedrive.LinkOptions;
$o.scope = "organization";
$o.expiration = "2027-01-31T00:00:00Z";
onedrive.createLinkWith($c, "/Documents/plan.pdf", "edit", $o);
```

The type is `view`, `edit` or `embed` (`embed` on personal drives only).
`scope` is `anonymous`, `organization` or `users`, "" for the tenant's
default; `expiration` is ISO 8601 UTC; `password` (personal drives) asks
visitors for one. Graph returns an existing equal link instead of making a
second one.

## Permissions

```jennifer
for (def p in onedrive.permissions($c, "/Documents/plan.pdf")) {
    io.printf("%s %s %s %s\n", $p.id, $p.linkType, $p.linkScope, $p.grantedTo);
}
onedrive.deletePermission($c, "/Documents/plan.pdf", $link.id);
```

`grantedTo` is the grantee's e-mail address, else their display name, else
the invited address; "" for a link. An inherited permission cannot be
deleted on the item (Graph refuses).

## Invitations

```jennifer
onedrive.invite($c, "/Documents/plan.pdf", ["bob@example.com"], "write");

def inv as onedrive.InviteOptions;
$inv.message = "Please review";
$inv.noNotification = true;
onedrive.inviteWith($c, "/Documents/plan.pdf", ["eve@example.com"], "read", $inv);
```

The role is `read` or `write`. By default recipients must sign in and get
an e-mail; `noSignIn` and `noNotification` turn those off, not both (Graph
requires one of them). Addresses are checked before the request.
