<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Files and folders

## References

Every item function takes a reference: a path when it starts with `/`, an
item id otherwise.

```jennifer
def byPath as onedrive.Item init onedrive.item($c, "/Documents/report.pdf");
def byId as onedrive.Item init onedrive.item($c, $byPath.id);
```

A path addresses `<drive>/root:/Documents/report.pdf`, each segment
percent-encoded; `/` is the root. Before a request is sent, the deck refuses
a path that is not absolute, has an empty segment or a trailing `/`, is
longer than `MAX_PATH` (400) characters, or has a segment OneDrive™ would
refuse (`onedrive.isValidName`): empty, over 255 characters, holding
`" * : < > ? / \ |` or a control character, with a leading or trailing
space, `.` or `..`, a reserved name (`CON`, `PRN`, `AUX`, `NUL`,
`COM0`-`COM9`, `LPT0`-`LPT9`, `.lock`, `desktop.ini`), starting with `~$`,
or holding `_vti_`. An id must match `[A-Za-z0-9!._,@=+-]`, up to 512
characters.

## Reading

```jennifer
if (onedrive.exists($c, "/Documents/old.pdf")) {
    onedrive.remove($c, "/Documents/old.pdf");
}
for (def it in onedrive.children($c, "/Documents")) {
    io.printf("%s %s %d\n", $it.id, $it.path, $it.size);
}
for (def hit in onedrive.search($c, "invoice 2026")) {
    io.printf("%s\n", $hit.webUrl);
}
```

`exists` is false for a 404 whose Graph error code is `itemNotFound`; any
other refusal throws. `children` and `search` follow `@odata.nextLink`
until the last page, at most `Options.maxPages` pages (`MAX_PAGES`, 1000),
and refuse a next link that is not under the client's Graph URL (the token
goes with it).

`Item.path` is built from the parent's path Graph reports
(`parentReference.path`, `/drive/root:/Documents`); it is "" when Graph
sends none, as in search results. A reply item without an `id`, without a
`name` (unless deleted), or with a field of the wrong type is refused.

## Changing

```jennifer
def folder as onedrive.Item init onedrive.mkdirAll($c, "/Projects/2026/q1");
onedrive.mkdir($c, $folder.id, "drafts");
onedrive.rename($c, "/Projects/2026/q1/drafts", "draft");
onedrive.move($c, "/Projects/2026/q1/draft", "/Projects", "draft-q1");
onedrive.remove($c, "/Projects/draft-q1");
```

`mkdir` refuses a taken name (conflict behaviour `fail`). `mkdirAll` makes
one request for a folder that exists; for a missing one, it probes upwards
to the first existing folder and makes each missing one below it; a file in
the way throws. `move` takes the destination folder by path or id (a path
costs one lookup) and a new name, "" to keep it. `remove` moves an item to
the recycle bin; the root cannot be removed, renamed or moved.

## Copying

Graph copies in the background. `copy` returns the monitor URL;
`waitCopy` polls it every `COPY_INTERVAL_MS` (1 s) for at most
`COPY_DEADLINE_MS` (5 minutes) and returns the new item's id.

```jennifer
def monitor as string init onedrive.copy($c, "/Templates/plan.docx", "/Projects", "plan-2026.docx");
def w as onedrive.WaitOptions;
$w.deadlineMs = 60000;
def newId as string init onedrive.waitCopyWith($c, $monitor, $w);
```

The monitor URL is pre-authenticated: the token is not sent to it.
`copyStatus` polls once. A copy that ends `failed` throws a `OneDriveError`
with the monitor's error code; the deadline throws kind `"timeout"`.

## Any other endpoint

```jennifer
def recent as json.Value init onedrive.call($c, "GET", "/me/drive/recent", "");
```
