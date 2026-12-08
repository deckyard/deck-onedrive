<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Versions

```jennifer
for (def v in onedrive.versions($c, "/Documents/plan.docx")) {
    io.printf("%s %d %s %s\n", $v.id, $v.size, $v.modified, $v.modifiedBy);
}
onedrive.downloadVersion($c, "/Documents/plan.docx", "2.0", "plan-v2.docx");
onedrive.restoreVersion($c, "/Documents/plan.docx", "2.0");
```

`versions` lists a file's versions as Graph returns them, newest first.
`downloadVersion` works as
`download` (redirect without the token, streamed to a temporary file,
`DOWNLOAD_LIMIT`); `downloadVersionWith` takes `DownloadOptions`.
`restoreVersion` makes a version current; the current content becomes a new
version. Version ids are checked like item ids.
