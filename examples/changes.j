#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * Print what changed in the drive since the last run. The delta link is kept
 * in `onedrive-delta.txt`; the first run lists everything.
 *
 *   ONEDRIVE_CLIENT_ID=<application id> jennifer run examples/changes.j
 *
 * Run examples/signin.j first (ONEDRIVE_TOKEN, default `onedrive-token.json`).
 */
use fs;
use io;
use os;
use strings;

import "oauth.j" as oauth;
import "../src/onedrive.j" as onedrive;

if (not os.hasEnv("ONEDRIVE_CLIENT_ID")) {
    throw Error{kind: "usage", message: "set ONEDRIVE_CLIENT_ID"};
}
def tokenFile as string init "onedrive-token.json";
if (os.hasEnv("ONEDRIVE_TOKEN")) {
    $tokenFile = os.getEnv("ONEDRIVE_TOKEN");
}
def cfg as oauth.Config init onedrive.config("common", os.getEnv("ONEDRIVE_CLIENT_ID"), "");
def c as onedrive.Client init onedrive.fromTokenFile($cfg, $tokenFile);

def state as string init "onedrive-delta.txt";
def link as string init "";
if (fs.exists($state)) {
    $link = strings.trim(fs.readString($state));
}
def d as onedrive.Delta init onedrive.delta($c, $link);
if ($d.reset) {
    io.printf("the service asked for a full resync: this is every item\n");
}
for (def it in $d.items) {
    if ($it.deleted) {
        io.printf("deleted  %s\n", $it.id);
    } else {
        io.printf("changed  %s\n", $it.path);
    }
}
fs.writeString($state, $d.deltaLink + "\n");
