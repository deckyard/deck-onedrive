<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Delta

`delta` returns what changed in the drive since a delta link, and the link
for the next round. The first round (link "") lists every item.

```jennifer
def link as string init "";
if (fs.exists("delta.txt")) {
    $link = fs.readString("delta.txt");
}
def d as onedrive.Delta init onedrive.delta($c, $link);
if ($d.reset) {
    io.printf("full resync\n");
}
for (def it in $d.items) {
    if ($it.deleted) {
        io.printf("gone %s\n", $it.id);
    } else {
        io.printf("new or changed %s\n", $it.name);
    }
}
fs.writeString("delta.txt", $d.deltaLink);
```

Each round follows `@odata.nextLink` pages, at most `Options.maxPages`
(past it: kind `"limit"`), until a page carries `@odata.deltaLink`. A page
with neither, or both, is refused, as is a link that is not under the
client's Graph URL.

Deleted items have `deleted` set; on business drives they may have no name.
The same item can appear more than once in a round: the last one counts.

When the service refuses an old link with 410 (Graph's `resyncRequired`
codes), the round starts over, from the URL in the reply's `Location` when
there is one, else from the drive's first delta, and `reset` is true:
`items` is then the whole drive, to be reconciled with local state. A
second 410 in the same round throws.

`deltaLatest` returns a link for the drive as it is now without listing
it (`?token=latest`), for a sync that only cares about later changes.
