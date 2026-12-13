<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Uploads and downloads

## Downloading

```jennifer
def n as int init onedrive.download($c, "/Photos/2026/beach.jpg", "beach.jpg");
def o as onedrive.DownloadOptions;
$o.maxBytes = math.MAX_INT;
onedrive.downloadWith($c, $bigId, "/data/video.mp4", $o);
```

Graph answers `GET .../content` with a 302 to a pre-authenticated URL on
another host. The deck follows it itself, **without** the Authorization
header: the token never reaches the download host. A second redirect, or a
download URL that is not https, is refused. The body is streamed
(`http.openStream`) into an owner-only temporary file beside the
destination, which then replaces the destination; on any failure the
temporary file is removed and the destination is untouched. The body is
capped at `maxBytes` (0 for `DOWNLOAD_LIMIT`, 1 GiB; `math.MAX_INT` for no
cap): past it the download throws kind `"limit"`. The destination's folder
must exist.

### Into memory

```jennifer
def b as bytes init onedrive.downloadBytes($c, "/Notes/hello.txt");
def o as onedrive.DownloadOptions;
$o.maxBytes = 1048576;
def small as bytes init onedrive.downloadBytesWith($c, $id, $o);
```

`downloadBytes` follows the same redirect without the token and returns the
body instead of writing a file. Its default cap is `BYTES_LIMIT` (64 MiB);
`maxBytes` sets another, and past it the call throws kind `"limit"`.

## Small uploads

```jennifer
onedrive.putBytes($c, encoding.encode("utf-8", "hello\n"), "/Notes/hello.txt");
onedrive.upload($c, "report.pdf", "/Documents/report.pdf");
```

Up to `SIMPLE_UPLOAD_LIMIT` (4 MiB) a file goes in one PUT to
`.../root:/<path>:/content`; `upload` streams it from disk (`http.sendFile`),
`putBytes` sends bytes in memory. The folder must exist (`mkdirAll` first).

## Large uploads

Above 4 MiB, `upload` opens an upload session (`createUploadSession`) and
sends the file in fragments of `DEFAULT_FRAGMENT` (10 MiB) to the session's
pre-authenticated URL, again without the token. Each fragment carries its
`Content-Range`; the service answers with the ranges it still expects
(`nextExpectedRanges`), and the next fragment starts at the first of them.

A fragment that fails (429, 5xx, 416, or a transport error) is followed by
a status request to the session and resent from the range the service
reports, within `Options.maxAttempts` attempts; a 404 (the session expired)
or another 4xx throws at once. When `uploadWith` gives up, it cancels the
session (`DELETE` on its URL).

## Options

```jennifer
def o as onedrive.UploadOptions;
$o.conflict = "replace";
$o.fragmentBytes = 20 * onedrive.FRAGMENT_UNIT;
onedrive.uploadWith($c, "backup.tar", "/Backups/backup.tar", $o);
```

| Field | Meaning |
|---|---|
| `conflict` | when the name is taken: `fail` ("", the default), `replace` or `rename` |
| `fragmentBytes` | a multiple of `FRAGMENT_UNIT` (320 KiB) up to `MAX_FRAGMENT` (60 MiB); 0 for 10 MiB |
| `useSession` | use an upload session for any size (not for an empty file) |

## Sessions by hand

To resume an upload in another run, keep the session:

```jennifer
def s as onedrive.UploadSession init onedrive.createSession($c, "/Backups/disk.img", $o);
# ... later, maybe after a crash ...
def it as onedrive.Item init onedrive.resume($c, $s, "disk.img", $o);
```

`resume` asks the session which ranges it expects (`sessionStatus`) and
sends the rest; it leaves the session open when it fails. `cancelSession`
drops it. The file must not change in between.
