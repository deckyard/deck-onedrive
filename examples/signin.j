#!/usr/bin/env -S jennifer run
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * Sign in with the device code flow, save the token, show the drive.
 *
 *   ONEDRIVE_CLIENT_ID=<application id> jennifer run examples/signin.j
 *
 * ONEDRIVE_TENANT picks the accounts (default `common`: personal, work and
 * school); ONEDRIVE_TOKEN the token file (default `onedrive-token.json`).
 * The application is a public client registered in Microsoft Entra with
 * "Allow public client flows" on.
 */
use io;
use os;

import "oauth.j" as oauth;
import "../src/onedrive.j" as onedrive;

if (not os.hasEnv("ONEDRIVE_CLIENT_ID")) {
    throw Error{kind: "usage", message: "set ONEDRIVE_CLIENT_ID"};
}
def tenant as string init "common";
if (os.hasEnv("ONEDRIVE_TENANT")) {
    $tenant = os.getEnv("ONEDRIVE_TENANT");
}
def tokenFile as string init "onedrive-token.json";
if (os.hasEnv("ONEDRIVE_TOKEN")) {
    $tokenFile = os.getEnv("ONEDRIVE_TOKEN");
}

def cfg as oauth.Config init onedrive.config($tenant, os.getEnv("ONEDRIVE_CLIENT_ID"), "");
def auth as oauth.DeviceAuth init oauth.deviceStart($cfg);
io.printf("open %s and enter %s\n", $auth.verificationUri, $auth.userCode);
def token as oauth.Token init oauth.deviceWait($cfg, $auth);
oauth.save($tokenFile, $token);

def c as onedrive.Client init onedrive.withTokenFile(onedrive.client($cfg, $token), $tokenFile);
def d as onedrive.Drive init onedrive.drive($c);
io.printf(
    "%s drive of %s: %d of %d bytes used\n",
    $d.driveType,
    $d.owner,
    $d.quotaUsed,
    $d.quotaTotal);
for (def it in onedrive.children($c, "/")) {
    if ($it.isFolder) {
        io.printf("%s/ (%d items)\n", $it.name, $it.childCount);
    } else {
        io.printf("%s %d bytes\n", $it.name, $it.size);
    }
}
