<!-- SPDX-License-Identifier: LGPL-3.0-only -->
<!-- SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev> -->

# Connecting

The deck signs in through the interpreter's `oauth` module against the
Microsoft™ identity platform's v2.0 endpoints
(`https://login.microsoftonline.com/<tenant>/oauth2/v2.0/devicecode` and
`.../token`). Register an application in Microsoft Entra™ first: a public
client ("Allow public client flows") for the device code flow, or a client
secret and application permissions for the client credentials grant.

## Settings

| Function | For |
|---|---|
| `onedrive.config(tenant, clientId, scope)` | a user signing in with the device code flow; `scope` "" is `SCOPE_FILES` |
| `onedrive.appConfig(tenant, clientId, clientSecret)` | the application acting as itself, scope `SCOPE_APP` |
| `onedrive.configAt(loginUrl, tenant, clientId, clientSecret, scope)` | another identity platform: a national cloud, a test server |

The tenant is `consumers` (personal Microsoft accounts), `organizations`
(work and school), `common` (both), a tenant id or a verified domain. The
client credentials grant needs a tenant id or domain.

| Scope | Grants |
|---|---|
| `SCOPE_FILES` | `Files.ReadWrite offline_access`: the user's own drive, with a refresh token |
| `SCOPE_FILES_ALL` | `Files.ReadWrite.All offline_access`: every file the user can reach (shared items, SharePoint libraries) |
| `SCOPE_APP` | `https://graph.microsoft.com/.default`: the application permissions an administrator granted |

## Signing a user in

```jennifer
def cfg as oauth.Config init onedrive.config("consumers", os.getEnv("ONEDRIVE_CLIENT_ID"), "");
def auth as oauth.DeviceAuth init oauth.deviceStart($cfg);
io.printf("open %s and enter %s\n", $auth.verificationUri, $auth.userCode);
def token as oauth.Token init oauth.deviceWait($cfg, $auth);
oauth.save("onedrive-token.json", $token);
def c as onedrive.Client init onedrive.withTokenFile(onedrive.client($cfg, $token), "onedrive-token.json");
```

Later runs read the file:

```jennifer
def c as onedrive.Client init onedrive.fromTokenFile($cfg, "onedrive-token.json");
```

Before each request the client checks the token's expiry (with `oauth`'s
30 s margin) and refreshes it with the refresh token; a 401 refreshes once
more and repeats the request. A refreshed token is saved to the token file
(`oauth.save`: owner-only, replaced atomically) and shared by every copy of
the client. `onedrive.token(c)` returns the current one. A token without a
refresh token cannot be renewed: the request throws and the user signs in
again.

## An application

```jennifer
def cfg as oauth.Config init onedrive.appConfig("contoso.com", $clientId, $secret);
def c as onedrive.Client init onedrive.withSiteDrive(onedrive.appClient($cfg), $siteId);
```

`appClient` gets a token with the client credentials grant at once and gets
a new one when it expires. An application has no `/me`: pick the drive.

## Choosing a drive

| Function | Drive route |
|---|---|
| `onedrive.withMyDrive(c)` | `/me/drive` (a user client's default) |
| `onedrive.withDrive(c, driveId)` | `/drives/<id>`: any drive, a document library |
| `onedrive.withUserDrive(c, userId)` | `/users/<id>/drive`: a user's OneDrive™ (object id or user principal name) |
| `onedrive.withSiteDrive(c, siteId)` | `/sites/<id>/drive`: a SharePoint™ site's default library |

`onedrive.drive(c)` reads the drive's id, type, owner and quota.

## Options

```jennifer
def o as onedrive.Options;
$o.timeoutMs = 60000;
$o.maxAttempts = 6;
$c = onedrive.withOptions($c, $o);
```

Every field is 0 for its default; `math.MAX_INT` lifts a cap; a negative
value is refused. See [Errors and limits](errors.md) for what each bounds.
`tlsOptions` takes a `net.TLSOptions` (a private CA in front of Graph, for
instance). `withGraphUrl(c, url)` points the client at a national cloud
(`https://graph.microsoft.us/v1.0`) or a test server; plain `http://` is
accepted only for this machine.
