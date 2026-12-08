#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * Upload a local file to a folder (made when missing), replacing an older
 * copy, then download it back next to the original and share a view link.
 *
 *   ONEDRIVE_CLIENT_ID=<application id> jennifer run examples/backup.j report.pdf /Backups
 *
 * Run examples/signin.j first: it writes the token file this example reads
 * (ONEDRIVE_TOKEN, default `onedrive-token.json`). Files over 4 MiB go
 * through an upload session.
 */
use io;
use os;
use path as paths;

import "oauth.j" as oauth;
import "../src/onedrive.j" as onedrive;

if (not os.hasEnv("ONEDRIVE_CLIENT_ID") or len(os.ARGS) != 3) {
    throw Error{kind: "usage", message: "set ONEDRIVE_CLIENT_ID; arguments: <file> <folder>"};
}
def tokenFile as string init "onedrive-token.json";
if (os.hasEnv("ONEDRIVE_TOKEN")) {
    $tokenFile = os.getEnv("ONEDRIVE_TOKEN");
}
def src as string init os.ARGS[1];
def folder as string init os.ARGS[2];

def cfg as oauth.Config init onedrive.config("common", os.getEnv("ONEDRIVE_CLIENT_ID"), "");
def c as onedrive.Client init onedrive.fromTokenFile($cfg, $tokenFile);

onedrive.mkdirAll($c, $folder);
def dest as string init $folder + "/" + paths.base($src);
def o as onedrive.UploadOptions;
$o.conflict = "replace";
def it as onedrive.Item init onedrive.uploadWith($c, $src, $dest, $o);
io.printf("uploaded %s (%d bytes, id %s)\n", $it.path, $it.size, $it.id);

def back as int init onedrive.download($c, $it.id, $src + ".check");
io.printf("downloaded %d bytes to %s.check\n", $back, $src);

def link as onedrive.Permission init onedrive.createLink($c, $it.id, "view");
io.printf("view link: %s\n", $link.linkUrl);
