#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * List a SharePoint site's document library as the application itself
 * (client credentials, no user), retrying throttled requests for longer.
 *
 *   ONEDRIVE_TENANT=contoso.com ONEDRIVE_CLIENT_ID=<application id> \
 *   ONEDRIVE_SECRET=<client secret> ONEDRIVE_SITE=<site id> jennifer run examples/app.j
 *
 * The application needs the Files.Read.All or Sites.Read.All application
 * permission, granted by an administrator.
 */
use io;
use os;

import "oauth.j" as oauth;
import "../src/onedrive.j" as onedrive;

for (def name in ["ONEDRIVE_TENANT", "ONEDRIVE_CLIENT_ID", "ONEDRIVE_SECRET", "ONEDRIVE_SITE"]) {
    if (not os.hasEnv($name)) {
        throw Error{kind: "usage", message: "set " + $name};
    }
}
def cfg as oauth.Config init onedrive.appConfig(
    os.getEnv("ONEDRIVE_TENANT"),
    os.getEnv("ONEDRIVE_CLIENT_ID"),
    os.getEnv("ONEDRIVE_SECRET"));
def o as onedrive.Options;
$o.maxAttempts = 8;
$o.retryDeadlineMs = 600000;
def c as onedrive.Client init onedrive.withOptions(
    onedrive.withSiteDrive(onedrive.appClient($cfg), os.getEnv("ONEDRIVE_SITE")),
    $o);
try {
    for (def it in onedrive.children($c, "/")) {
        io.printf("%s %s\n", $it.name, $it.modified);
    }
} catch (e) {
    if ($e.kind == onedrive.ERROR_KIND) {
        io.eprintf("refused: %s\n", $e.message);
        exit 1;
    }
    throw $e;
}
