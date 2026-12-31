# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0
# pragma-jennifer-capability: net

/**
 * OneDrive and SharePoint document libraries through the drive API of
 * Microsoft Graph v1.0.
 *
 * A `Client` holds an OAuth2 token from the core `oauth` module: a user's,
 * from the device code flow (`config`, then `oauth.deviceStart` and
 * `oauth.deviceWait`), refreshed when it expires and saved back to a token
 * file; or an application's, from the client credentials grant
 * (`appConfig`, `appClient`), acquired again when it expires. A user client
 * works on `/me/drive`; `withDrive`, `withUserDrive` and `withSiteDrive`
 * choose another drive, which an application client must do.
 *
 * Items are addressed by a reference: a path in the drive (`/Documents/a.txt`,
 * `/` for the root), or an item id (anything not starting with `/`). Names
 * and paths are checked against OneDrive's rules before a request is sent.
 *
 * Every failure is a `OneDriveError` (kind "onedrive", with the HTTP
 * `status`, Graph's error `code`, the `requestId` and the `retryAfter` the
 * service asked for), except: a reached cap (a reply, a download, a page
 * count) is kind "limit"; a deadline is "timeout"; a reply cut short is
 * "closed"; a network failure is the interpreter's `net.NetError` (kind
 * "net"); a token endpoint's refusal is `oauth.OAuthError` (kind "oauth");
 * a local file error is the `fs` library's (kind "fs"). Throttled requests
 * (429, 503) are retried within a bounded number of attempts and a total
 * deadline.
 *
 * @module onedrive
 * @see https://learn.microsoft.com/graph/api/resources/driveitem
 * @example
 *   def cfg as oauth.Config init onedrive.config("consumers", $clientId, onedrive.SCOPE_FILES);
 *   def c as onedrive.Client init onedrive.fromTokenFile($cfg, "onedrive-token.json");
 *   for (def it in onedrive.children($c, "/Documents")) {
 *       io.printf("%s %d\n", $it.name, $it.size);
 *   }
 */
use binary;
use convert;
use encoding;
use fs;
use json;
use kv;
use lists;
use maps;
use math;
use net;
use path as paths;
use regex;
use strings;
use time;
import "http.j" as http;
import "oauth.j" as oauth;
import "uri.j" as uri;

/** The `kind` of every error the deck throws. */
export def const ERROR_KIND as string init "onedrive";

/** Microsoft Graph v1.0, the usual base URL. */
export def const GRAPH_URL as string init "https://graph.microsoft.com/v1.0";

/** The Microsoft identity platform, where `config` and `appConfig` point. */
export def const LOGIN_URL as string init "https://login.microsoftonline.com";

/** Delegated scopes for the signed-in user's own files, with a refresh token. */
export def const SCOPE_FILES as string init "Files.ReadWrite offline_access";

/** Delegated scopes for every file the user can reach, with a refresh token. */
export def const SCOPE_FILES_ALL as string init "Files.ReadWrite.All offline_access";

/** The scope of the client credentials grant: the application's permissions. */
export def const SCOPE_APP as string init "https://graph.microsoft.com/.default";

/** The largest file sent in a single PUT: 4 MiB. Larger files use an upload session. */
export def const SIMPLE_UPLOAD_LIMIT as int init 4194304;

/** Upload session fragments are a multiple of this: 320 KiB. */
export def const FRAGMENT_UNIT as int init 327680;

/** The largest upload session fragment: 60 MiB. */
export def const MAX_FRAGMENT as int init 62914560;

/** The fragment size when `UploadOptions.fragmentBytes` is 0: 10 MiB. */
export def const DEFAULT_FRAGMENT as int init 10485760;

/** The largest JSON reply when `Options.replyLimit` is 0: 4 MiB. */
export def const REPLY_LIMIT as int init 4194304;

/** The largest download when `DownloadOptions.maxBytes` is 0: 1 GiB. */
export def const DOWNLOAD_LIMIT as int init 1073741824;

/** The largest in-memory download when `DownloadOptions.maxBytes` is 0: 64 MiB. */
export def const BYTES_LIMIT as int init 67108864;

/** The most pages one listing follows when `Options.maxPages` is 0. */
export def const MAX_PAGES as int init 1000;

/** Attempts of a throttled request when `Options.maxAttempts` is 0. */
export def const MAX_ATTEMPTS as int init 4;

/** How long retries of one request may take when `Options.retryDeadlineMs` is 0: 2 minutes. */
export def const RETRY_DEADLINE_MS as int init 120000;

/** The first wait without `Retry-After` when `Options.backoffMs` is 0: 1 s, doubled per retry. */
export def const BACKOFF_MS as int init 1000;

/** How long `waitCopy` waits when `WaitOptions.deadlineMs` is 0: 5 minutes. */
export def const COPY_DEADLINE_MS as int init 300000;

/** The pause between copy polls when `WaitOptions.intervalMs` is 0: 1 s. */
export def const COPY_INTERVAL_MS as int init 1000;

/** The values of `UploadOptions.conflict` besides "". */
export def const CONFLICTS as list of string init ["fail", "replace", "rename"];

/** The longest item name OneDrive accepts. */
export def const MAX_NAME as int init 255;

/** The longest item path OneDrive accepts, in characters. */
export def const MAX_PATH as int init 400;

/**
 * How a client talks to the service. Build it from the zero value: every 0
 * is the default, `math.MAX_INT` lifts a cap, a negative number is refused.
 *
 * @field timeoutMs {int} the idle timeout of each request; 0 for 30 s
 * @field replyLimit {int} the largest JSON reply; 0 for `REPLY_LIMIT`
 * @field maxPages {int} the most pages one listing follows; 0 for `MAX_PAGES`
 * @field maxAttempts {int} attempts of a throttled or failed request; 0 for `MAX_ATTEMPTS`, 1 for
 *   no retry
 * @field retryDeadlineMs {int} how long retries of one request may take; 0 for `RETRY_DEADLINE_MS`
 * @field backoffMs {int} the first wait when the service names none; 0 for `BACKOFF_MS`
 * @field tlsOptions {net.TLSOptions} certificate checking for every request
 */
export def struct Options {
    timeoutMs as int,
    replyLimit as int,
    maxPages as int,
    maxAttempts as int,
    retryDeadlineMs as int,
    backoffMs as int,
    tlsOptions as net.TLSOptions
};

/**
 * A connection to one drive. Build it with `client`, `appClient` or
 * `fromTokenFile` and the `with*` functions. Copies share the token: a
 * refresh made through one is seen by all.
 *
 * @field graphUrl {string} the Graph base URL, `GRAPH_URL` unless `withGraphUrl` changed it
 * @field drive {string} the drive's route: `/me/drive`, `/drives/<id>`, `/users/<id>/drive` or
 *   `/sites/<id>/drive`; "" until an application client chooses one
 * @field config {oauth.Config} the OAuth2 settings, for refreshing the token
 * @field appOnly {bool} whether the token comes from the client credentials grant
 * @field tokens {kv.Store} the current token, shared by copies
 * @field tokenFile {string} where a refreshed token is saved; "" for nowhere
 * @field options {Options} timeouts, caps and retries
 */
export def struct Client {
    graphUrl as string,
    drive as string,
    config as oauth.Config,
    appOnly as bool,
    tokens as kv.Store,
    tokenFile as string,
    options as Options
};

/**
 * A drive.
 *
 * @field id {string} the drive id
 * @field driveType {string} `personal`, `business` or `documentLibrary`
 * @field owner {string} the owner's display name; "" when Graph names none
 * @field quotaTotal {int} bytes in all
 * @field quotaUsed {int} bytes used
 * @field quotaRemaining {int} bytes left
 * @field quotaState {string} `normal`, `nearing`, `critical` or `exceeded`
 */
export def struct Drive {
    id as string,
    driveType as string,
    owner as string,
    quotaTotal as int,
    quotaUsed as int,
    quotaRemaining as int,
    quotaState as string
};

/**
 * A file or folder.
 *
 * @field id {string} the item id
 * @field name {string} the name; "" for a deleted item in a delta that has none
 * @field path {string} the path in the drive, from the parent's path as Graph reports it; "" when
 *   it reports none
 * @field size {int} bytes; a folder's is the sum of its contents
 * @field isFolder {bool} whether it is a folder
 * @field childCount {int} the number of children of a folder
 * @field mimeType {string} the media type of a file
 * @field eTag {string} the entity tag of the item
 * @field cTag {string} the entity tag of the content
 * @field created {string} when it was created, ISO 8601
 * @field modified {string} when it was last modified, ISO 8601
 * @field webUrl {string} where it opens in a browser
 * @field driveId {string} the drive it is on
 * @field parentId {string} the id of its folder; "" for the root
 * @field quickXorHash {string} the QuickXorHash of a file (base64); "" when Graph gives none
 * @field sha1Hash {string} the SHA-1 of a file (hex), personal drives only
 * @field sha256Hash {string} the SHA-256 of a file (hex), when Graph gives it
 * @field deleted {bool} whether a delta reports it deleted
 */
export def struct Item {
    id as string,
    name as string,
    path as string,
    size as int,
    isFolder as bool,
    childCount as int,
    mimeType as string,
    eTag as string,
    cTag as string,
    created as string,
    modified as string,
    webUrl as string,
    driveId as string,
    parentId as string,
    quickXorHash as string,
    sha1Hash as string,
    sha256Hash as string,
    deleted as bool
};

/**
 * One delta round: the changes since the last `deltaLink`.
 *
 * @field items {list of Item} the changed and deleted items, in Graph's order
 * @field deltaLink {string} where the next round starts
 * @field reset {bool} whether the service refused the old link (410) and this round started over:
 *   `items` is then the whole drive
 */
export def struct Delta {
    items as list of Item,
    deltaLink as string,
    reset as bool
};

/**
 * An upload session.
 *
 * @field uploadUrl {string} the pre-authenticated URL fragments go to
 * @field expiration {string} when the session expires, ISO 8601
 * @field nextRanges {list of string} the byte ranges the service still expects, `start-` or
 *   `start-end`
 */
export def struct UploadSession {
    uploadUrl as string,
    expiration as string,
    nextRanges as list of string
};

/**
 * The state of a copy.
 *
 * @field status {string} `notStarted`, `inProgress`, `completed`, `updating`, `waiting` or
 *   `deletePending`
 * @field percent {float} how far it is, 0.0 to 100.0
 * @field resourceId {string} the new item's id once `completed`; "" before
 */
export def struct CopyStatus {
    status as string,
    percent as float,
    resourceId as string
};

/**
 * A sharing link or a grant on an item.
 *
 * @field id {string} the permission id
 * @field roles {list of string} `read`, `write`, `owner`, ...
 * @field linkType {string} `view`, `edit` or `embed` for a link; "" for a grant
 * @field linkScope {string} `anonymous`, `organization` or `users` for a link
 * @field linkUrl {string} the link to share
 * @field expiration {string} when it expires, ISO 8601; "" for never
 * @field grantedTo {string} the e-mail address or display name it was granted to; "" for a link
 * @field hasPassword {bool} whether the link asks for a password
 */
export def struct Permission {
    id as string,
    roles as list of string,
    linkType as string,
    linkScope as string,
    linkUrl as string,
    expiration as string,
    grantedTo as string,
    hasPassword as bool
};

/**
 * A version of a file.
 *
 * @field id {string} the version id
 * @field size {int} bytes
 * @field modified {string} when it was written, ISO 8601
 * @field modifiedBy {string} the display name of who wrote it; "" when Graph names none
 */
export def struct Version {
    id as string,
    size as int,
    modified as string,
    modifiedBy as string
};

/**
 * Settings of a download.
 *
 * @field maxBytes {int} the largest body; 0 for `DOWNLOAD_LIMIT` (`BYTES_LIMIT` in memory),
 *   `math.MAX_INT` for none
 */
export def struct DownloadOptions {
    maxBytes as int
};

/**
 * Settings of an upload.
 *
 * @field conflict {string} what happens when the name is taken: `fail` (or ""), `replace` or
 *   `rename`
 * @field fragmentBytes {int} the fragment size of an upload session, a multiple of `FRAGMENT_UNIT`
 *   up to `MAX_FRAGMENT`; 0 for `DEFAULT_FRAGMENT`
 * @field useSession {bool} use an upload session even for a file a single PUT could carry
 */
export def struct UploadOptions {
    conflict as string,
    fragmentBytes as int,
    useSession as bool
};

/**
 * How long `waitCopyWith` waits.
 *
 * @field deadlineMs {int} the most time in all; 0 for `COPY_DEADLINE_MS`
 * @field intervalMs {int} the pause between polls; 0 for `COPY_INTERVAL_MS`
 */
export def struct WaitOptions {
    deadlineMs as int,
    intervalMs as int
};

/**
 * Settings of a sharing link.
 *
 * @field scope {string} `anonymous`, `organization` or `users`; "" for the tenant's default
 * @field expiration {string} when it expires, ISO 8601 UTC (`2027-01-31T00:00:00Z`); "" for never
 * @field password {string} a password visitors must give (personal OneDrive); "" for none
 */
export def struct LinkOptions {
    scope as string,
    expiration as string,
    password as string
};

/**
 * Settings of an invitation.
 *
 * @field message {string} a note in the invitation e-mail; "" for none
 * @field expiration {string} when the grant expires, ISO 8601 UTC; "" for never
 * @field noSignIn {bool} let recipients open the item without signing in
 * @field noNotification {bool} send no e-mail; not together with `noSignIn`
 */
export def struct InviteOptions {
    message as string,
    expiration as string,
    noSignIn as bool,
    noNotification as bool
};

/**
 * A failed OneDrive request. Every error of kind `"onedrive"` is one, so
 * its fields are safe to read once the kind matches.
 *
 * @field kind {string} always `"onedrive"` (`ERROR_KIND`)
 * @field message {string} `onedrive: <request>: HTTP <status>: <code>: <reason>`, or what went
 *   wrong
 * @field status {int} the HTTP status; 0 when the failure is not a refused request
 * @field code {string} Graph's `error.code` (`itemNotFound`, `nameAlreadyExists`, ...); "" when
 *   none
 * @field requestId {string} the `request-id` Microsoft support asks for; "" when none
 * @field retryAfter {int} milliseconds the service asked to wait (`Retry-After`); 0 when it named
 *   none
 */
export def struct OneDriveError {
    kind as string,
    message as string,
    status as int,
    code as string,
    requestId as string,
    retryAfter as int
};

# A reply: status, lower-case headers, the body as text.
def struct Reply {
    status as int,
    headers as map of string to string,
    body as string
};

# A request body.
def struct Body {
    data as bytes
};

# One page of a listing.
def struct Page {
    items as list of Item,
    nextLink as string,
    deltaLink as string
};

# The characters a name may not hold: OneDrive's `" * : < > ? / \ |` and
# control characters.
def const BAD_CHARS as string init '["*:<>?/\\|\x00-\x1f\x7f]';

# Whole names OneDrive refuses, lower case.
def const RESERVED as list of string init [
    ".lock",
    "con",
    "prn",
    "aux",
    "nul",
    "com0",
    "com1",
    "com2",
    "com3",
    "com4",
    "com5",
    "com6",
    "com7",
    "com8",
    "com9",
    "lpt0",
    "lpt1",
    "lpt2",
    "lpt3",
    "lpt4",
    "lpt5",
    "lpt6",
    "lpt7",
    "lpt8",
    "lpt9",
    "desktop.ini"
];

# An item, drive, user, site, permission or version id: no `/`, `:`, `?`,
# `#`, `%` or white space, so it is a URL path segment as it is.
def const ID_PATTERN as string init '^[A-Za-z0-9!._,@=+-]{1,512}$';

# A tenant: `common`, `organizations`, `consumers`, a GUID or a domain.
def const TENANT_PATTERN as string init
    '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$';

# An e-mail address for an invitation.
def const EMAIL_PATTERN as string init
    '^[^@\x00-\x20\x7f-\x9f]+@[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?' +
    '(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$';

# An ISO 8601 UTC time, as Graph takes it.
def const TIME_PATTERN as string init '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}' +
    '(\.[0-9]{1,7})?Z$';

# A range an upload session expects.
def const RANGE_PATTERN as string init '^[0-9]{1,18}-([0-9]{1,18})?$';

# A Retry-After of whole seconds.
def const SECONDS_PATTERN as string init '^[0-9]{1,7}$';

# Control characters, kept out of passwords and messages.
def const CONTROL as string init '[\x00-\x1f\x7f-\x9f]';

# White space and control characters, which no URL, id or token holds.
def const SPACE_OR_CONTROL as string init '[\x00-\x20\x7f-\x9f]';

# The copy states. `failed` and `deleteFailed` end a copy with an error.
def const COPY_STATES as list of string init [
    "notStarted",
    "inProgress",
    "completed",
    "updating",
    "waiting",
    "deletePending",
    "failed",
    "deleteFailed"
];

# How much of a caller's or the service's string an error message shows, and
# how much of a route.
def const SHOWN as int init 80;
def const REASON as int init 300;
def const ROUTE_SHOWN as int init 200;

# The longest single wait between retries without a Retry-After.
def const MAX_BACKOFF_MS as int init 30000;

# The most of a refused download's body read for its error.
def const ERROR_BODY_LIMIT as int init 65536;

# The kv key of the current token.
def const TOKEN_KEY as string init "token";

# --- errors -----------------------------------------------------------------

# fail throws the OneDriveError of a local check or a malformed reply.
func fail(message as string) {
    throw OneDriveError{
        kind: ERROR_KIND,
        message: "onedrive: " + $message,
        status: 0,
        code: "",
        requestId: "",
        retryAfter: 0
    };
}

# plain cuts a string to `most` characters of printable ASCII (anything else
# becomes `?`), so a message stays one line and carries no terminal escape.
func plain(text as string, most as int) {
    def cut as string init $text;
    def more as string init "";
    if (len($cut) > $most) {
        $cut = $cut[0..$most];
        $more = "...";
    }
    return regex.replace('[^\x20-\x7e]', $cut, "?") + $more;
}

# shown quotes a caller's or the service's string for a message.
func shown(text as string) {
    return "\"" + plain($text, SHOWN) + "\"";
}

# shownUrl quotes a caller's URL for a message, without a user and password.
func shownUrl(url as string) {
    if (not strings.contains($url, "@")) {
        return shown($url);
    }
    def scheme as string init "";
    if (strings.contains($url, "://")) {
        $scheme = $url[..strings.indexOf($url, "://") + 3];
    }
    return shown($scheme + "...@" + $url[strings.lastIndexOf($url, "@") + 1..]);
}

# said names a request for a message: the method and the route, cut.
func said(method as string, route as string) {
    return $method + " " + plain($route, ROUTE_SHOWN);
}

# passesOn tells whether a failed request's error goes on unchanged: a network
# failure (its fields intact), a cancelled task, a local file error.
func passesOn(kind as string) {
    return $kind == "net" or $kind == "cancelled" or $kind == "fs";
}

# transport throws the error of a request that got no usable reply, once
# `passesOn` said no. A reached cap, a deadline and a reply cut short keep
# their kind with the request named; the rest (a malformed reply) is a
# OneDriveError. It takes the kind and message rather than the caught value,
# which may be a struct of the `http` module or a plain Error.
func transport(what as string, kind as string, message as string) {
    if (lists.contains(["limit", "timeout", "closed"], $kind)) {
        throw Error{kind: $kind, message: "onedrive: " + $what + ": " + $message};
    }
    fail($what + ": " + plain($message, REASON));
}

# graphError reads Graph's error object from a refused reply's body: its code,
# message and request id ("" each when the body has none).
func graphError(body as string) {
    def out as map of string to string init {"code": "", "message": "", "requestId": ""};
    def doc as json.Value init json.decode("null");
    try {
        $doc = json.decode($body);
    } catch (e) {
        return $out;
    }
    if (json.typeOf($doc, "/error") != "map") {
        return $out;
    }
    if (json.typeOf($doc, "/error/code") == "string") {
        $out["code"] = plain(json.asString($doc, "/error/code"), REASON);
    }
    if (json.typeOf($doc, "/error/message") == "string") {
        $out["message"] = json.asString($doc, "/error/message");
    }
    if (json.typeOf($doc, "/error/innerError/request-id") == "string") {
        $out["requestId"] = plain(json.asString($doc, "/error/innerError/request-id"), SHOWN);
    }
    return $out;
}

# headerOf is a reply header, "" when absent.
func headerOf(headers as map of string to string, name as string) {
    if (maps.has($headers, $name)) {
        return $headers[$name];
    }
    return "";
}

# hasRetryAfter reports whether a reply names a wait in whole seconds (an
# HTTP date is not used).
func hasRetryAfter(headers as map of string to string) {
    return regex.matches(SECONDS_PATTERN, strings.trim(headerOf($headers, "retry-after")));
}

# retryAfterMs is a reply's Retry-After in milliseconds; 0 without one.
func retryAfterMs(headers as map of string to string) {
    if (not hasRetryAfter($headers)) {
        return 0;
    }
    return convert.toInt(strings.trim($headers["retry-after"])) * 1000;
}

# refused throws the OneDriveError of a reply that is not a success.
func refused(what as string, r as Reply) {
    def g as map of string to string init graphError($r.body);
    def requestId as string init $g["requestId"];
    if (maps.has($r.headers, "request-id")) {
        $requestId = plain($r.headers["request-id"], SHOWN);
    }
    def text as string init "HTTP " + convert.toString($r.status);
    if ($g["code"] != "") {
        $text = $text + ": " + $g["code"];
    }
    if (strings.trim($g["message"]) != "") {
        $text = $text + ": " + plain(strings.trim($g["message"]), REASON);
    }
    throw OneDriveError{
        kind: ERROR_KIND,
        message: "onedrive: " + $what + ": " + $text,
        status: $r.status,
        code: $g["code"],
        requestId: $requestId,
        retryAfter: retryAfterMs($r.headers)
    };
}

# --- input checks -------------------------------------------------------------

/**
 * Whether OneDrive accepts a name for a file or folder: 1 to `MAX_NAME`
 * characters, none of `" * : < > ? / \ |` or a control character, no
 * leading or trailing space, not `.` or `..`, not a reserved name (`CON`,
 * `PRN`, `AUX`, `NUL`, `COM0`-`COM9`, `LPT0`-`LPT9`, `.lock`,
 * `desktop.ini`, in any case), not starting with `~$`, no `_vti_`.
 *
 * @param name {string} the name
 * @return {bool} whether it is valid
 * @example
 *   onedrive.isValidName("report.pdf");   # true
 *   onedrive.isValidName("a:b");          # false
 */
export func isValidName(name as string) as bool {
    if ($name == "" or len($name) > MAX_NAME or $name == "." or $name == "..") {
        return false;
    }
    if (regex.matches(BAD_CHARS, $name) or strings.trim($name) != $name) {
        return false;
    }
    if (lists.contains(RESERVED, strings.lower($name))) {
        return false;
    }
    return not (strings.startsWith($name, "~$") or strings.contains($name, "_vti_"));
}

# checkName refuses a name OneDrive would refuse.
func checkName(name as string) {
    if (not isValidName($name)) {
        fail("not a valid OneDrive name: " + shown($name) +
            " (1 to 255 characters, none of \" * : < > ? / \\ |, no control characters, " +
            "no leading or trailing space, not a reserved name)");
    }
    return $name;
}

# checkPath refuses a path that is not absolute, has an empty segment, a
# trailing `/` (but the root) or a segment that is not a valid name, or is
# longer than MAX_PATH.
func checkPath(path as string) {
    if ($path == "/") {
        return $path;
    }
    if (not strings.startsWith($path, "/") or len($path) > MAX_PATH) {
        fail("a path starts with / and has at most 400 characters: " + shown($path));
    }
    for (def seg in strings.split($path[1..], "/")) {
        if (not isValidName($seg)) {
            fail("a path holds only valid OneDrive names: " + shown($path) + " has " + shown($seg));
        }
    }
    return $path;
}

# checkId refuses an id that would not be one URL path segment, a dot segment
# (`.`, `..`) included.
func checkId(id as string, what as string) {
    if (not regex.matches(ID_PATTERN, $id) or strings.trimLeftSet($id, ".") == "") {
        fail("not a valid " + $what + ": " + shown($id));
    }
    return $id;
}

# checkRef checks an item reference: a path when it starts with `/`, else an
# item id.
func checkRef(ref as string) {
    if (strings.startsWith($ref, "/")) {
        return checkPath($ref);
    }
    return checkId($ref, "item id (or a path starting with /)");
}

# checkConflict resolves a conflict behaviour: "" is "fail".
func checkConflict(conflict as string) {
    if ($conflict == "") {
        return "fail";
    }
    if (not lists.contains(CONFLICTS, $conflict)) {
        fail("the conflict behaviour is fail, replace or rename, got " + shown($conflict));
    }
    return $conflict;
}

# checkTime refuses an expiry that is not ISO 8601 UTC.
func checkTime(stamp as string) {
    if (not regex.matches(TIME_PATTERN, $stamp)) {
        fail("a time is ISO 8601 UTC (2027-01-31T00:00:00Z), got " + shown($stamp));
    }
    return $stamp;
}

# parentOf is the folder of a path ("/" for a top-level item).
func parentOf(path as string) {
    def k as int init strings.lastIndexOf($path, "/");
    if ($k <= 0) {
        return "/";
    }
    return $path[0..$k];
}

# nameOf is the last segment of a path.
func nameOf(path as string) {
    return $path[strings.lastIndexOf($path, "/") + 1..];
}

# encodedPath percent-encodes each segment of a checked path.
func encodedPath(path as string) {
    def parts as list of string init [];
    for (def seg in strings.split($path[1..], "/")) {
        $parts[] = uri.encode($seg);
    }
    return "/" + strings.join($parts, "/");
}

# isLoopbackHost reports whether a lower-case host is this machine.
func isLoopbackHost(host as string) {
    if ($host == "localhost" or $host == "[::1]") {
        return true;
    }
    return regex.matches('^127(\.(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])){3}$', $host);
}

# urlOk reports whether a URL may carry a request: https, or http to this
# machine; no white space, control character, user part or fragment.
func urlOk(url as string) {
    if (regex.matches('[\x00-\x20\x7f-\x9f#]', $url)) {
        return false;
    }
    def u as uri.Uri;
    try {
        $u = uri.parse($url);
    } catch (e) {
        return false;
    }
    if ($u.host == "" or $u.user != "" or strings.contains($u.host, "@")) {
        return false;
    }
    def scheme as string init strings.lower($u.scheme);
    if ($scheme == "https") {
        return true;
    }
    return $scheme == "http" and isLoopbackHost(strings.lower($u.host));
}

# --- configuration --------------------------------------------------------------

# checkTenant refuses a tenant that is not a name Microsoft takes in a URL.
func checkTenant(tenant as string) {
    if (len($tenant) > 253 or not regex.matches(TENANT_PATTERN, $tenant)) {
        fail("the tenant is common, organizations, consumers, a tenant id or a domain, got " +
            shown($tenant));
    }
    return $tenant;
}

/**
 * The OAuth2 settings of an application registered in a Microsoft identity
 * platform at `loginUrl`: the v2.0 token and device code endpoints of a
 * tenant. `config` and `appConfig` call it with `LOGIN_URL`; another URL
 * serves a national cloud or a test server.
 *
 * @param loginUrl {string} the identity platform, `https://...` (plain `http://` only to this
 *   machine), no trailing `/`
 * @param tenant {string} `common`, `organizations`, `consumers`, a tenant id or a verified domain
 * @param clientId {string} the application (client) id
 * @param clientSecret {string} the client secret; "" for a public client
 * @param scope {string} the space-separated scopes
 * @return {oauth.Config} the settings
 * @throws {OneDriveError} kind "onedrive" for a bad URL, tenant or client id
 * @example
 *   def cfg as oauth.Config init onedrive.configAt("https://login.microsoftonline.us",
 *       "contoso.com", $clientId, "", onedrive.SCOPE_FILES_ALL);
 */
export func configAt(
    loginUrl as string,
    tenant as string,
    clientId as string,
    clientSecret as string,
    scope as string) as oauth.Config {
    def shape as bool init urlOk($loginUrl) and not strings.contains($loginUrl, "?");
    if (not $shape or strings.endsWith($loginUrl, "/")) {
        fail("the login URL is https:// (http:// only to this machine) without a query or a " +
            "trailing /, got " + shownUrl($loginUrl));
    }
    if ($clientId == "" or regex.matches(SPACE_OR_CONTROL, $clientId)) {
        fail("the client id is not empty and holds no space or control character");
    }
    if (regex.matches(CONTROL, $clientSecret) or regex.matches(CONTROL, $scope)) {
        fail("the client secret and the scope hold no control character");
    }
    def base as string init $loginUrl + "/" + checkTenant($tenant) + "/oauth2/v2.0";
    return oauth.Config{
        tokenUrl: $base + "/token",
        deviceUrl: $base + "/devicecode",
        authorizeUrl: $base + "/authorize",
        clientId: $clientId,
        clientSecret: $clientSecret,
        scope: $scope
    };
}

/**
 * The OAuth2 settings for signing a user in with the device code flow
 * (`oauth.deviceStart`, `oauth.deviceWait`) on a public client.
 *
 * @param tenant {string} `consumers` for personal accounts, `organizations` for work and school,
 *   `common` for both, or a tenant id or domain
 * @param clientId {string} the application (client) id
 * @param scope {string} the scopes; "" for `SCOPE_FILES`
 * @return {oauth.Config} the settings
 * @throws {OneDriveError} kind "onedrive" for a bad tenant or client id
 * @example
 *   def cfg as oauth.Config init onedrive.config("common", $clientId, "");
 */
export func config(tenant as string, clientId as string, scope as string) as oauth.Config {
    def s as string init $scope;
    if ($s == "") {
        $s = SCOPE_FILES;
    }
    return configAt(LOGIN_URL, $tenant, $clientId, "", $s);
}

/**
 * The OAuth2 settings of an application acting as itself (client
 * credentials, scope `SCOPE_APP`). The tenant must be a tenant id or
 * domain: the client credentials grant has no multi-tenant endpoint.
 *
 * @param tenant {string} a tenant id or verified domain
 * @param clientId {string} the application (client) id
 * @param clientSecret {string} the client secret
 * @return {oauth.Config} the settings
 * @throws {OneDriveError} kind "onedrive" for `common`, `organizations` or `consumers`, an empty
 *   secret or a bad tenant or client id
 * @example
 *   def cfg as oauth.Config init onedrive.appConfig($tenantId, $clientId, $secret);
 */
export func appConfig(
    tenant as string,
    clientId as string,
    clientSecret as string) as oauth.Config {
    if (lists.contains(["common", "organizations", "consumers"], strings.lower($tenant))) {
        fail("the client credentials grant needs a tenant id or domain, not " + shown($tenant));
    }
    if ($clientSecret == "") {
        fail("the client credentials grant needs a client secret");
    }
    return configAt(LOGIN_URL, $tenant, $clientId, $clientSecret, SCOPE_APP);
}

# --- clients ---------------------------------------------------------------------

# checkToken refuses a token that cannot authenticate a request.
func checkToken(t as oauth.Token) {
    if ($t.accessToken == "" or regex.matches(SPACE_OR_CONTROL, $t.accessToken)) {
        fail("the token has no access token, or one with a space or control character");
    }
    if ($t.tokenType != "" and strings.lower($t.tokenType) != "bearer") {
        fail("the token is not a bearer token: " + shown($t.tokenType));
    }
    return $t;
}

# newClient builds a client on a fresh token store.
func newClient(cfg as oauth.Config, t as oauth.Token, appOnly as bool, drive as string) {
    def store as kv.Store init kv.open();
    kv.set($store, TOKEN_KEY, json.encode(checkToken($t)), 0);
    def o as Options;
    return Client{
        graphUrl: GRAPH_URL,
        drive: $drive,
        config: $cfg,
        appOnly: $appOnly,
        tokens: $store,
        tokenFile: "",
        options: $o
    };
}

/**
 * A client for the signed-in user's drive (`/me/drive`) with a token from
 * the device code flow (or any delegated token). When the token expires,
 * the client refreshes it with `cfg` and its refresh token.
 *
 * @param cfg {oauth.Config} the settings the token was issued under
 * @param token {oauth.Token} the token
 * @return {Client} the client
 * @throws {OneDriveError} kind "onedrive" for a token without an access token
 * @example
 *   def auth as oauth.DeviceAuth init oauth.deviceStart($cfg);
 *   io.printf("open %s and enter %s\n", $auth.verificationUri, $auth.userCode);
 *   def c as onedrive.Client init onedrive.client($cfg, oauth.deviceWait($cfg, $auth));
 */
export func client(cfg as oauth.Config, token as oauth.Token) as Client {
    return newClient($cfg, $token, false, "/me/drive");
}

/**
 * A client for a user's drive whose token is in a file written by
 * `oauth.save`. Refreshed tokens are saved back to the file.
 *
 * @param cfg {oauth.Config} the settings the token was issued under
 * @param path {string} the token file
 * @return {Client} the client
 * @throws {oauth.OAuthError} kind "oauth" when the file is missing or not a saved token
 * @example
 *   def c as onedrive.Client init onedrive.fromTokenFile($cfg, "onedrive-token.json");
 */
export func fromTokenFile(cfg as oauth.Config, path as string) as Client {
    def c as Client init client($cfg, oauth.load($path));
    $c.tokenFile = $path;
    return $c;
}

/**
 * A client acting as the application itself: a token from the client
 * credentials grant, acquired again when it expires. There is no `/me`
 * drive for an application: choose one with `withDrive`, `withUserDrive`
 * or `withSiteDrive`.
 *
 * @param cfg {oauth.Config} settings from `appConfig`
 * @return {Client} the client
 * @throws {oauth.OAuthError} kind "oauth" when the token endpoint refuses
 * @example
 *   def c as onedrive.Client init onedrive.withSiteDrive(onedrive.appClient($cfg), $siteId);
 */
export func appClient(cfg as oauth.Config) as Client {
    if ($cfg.clientSecret == "") {
        fail("an application client needs a client secret");
    }
    return newClient($cfg, oauth.clientCredentials($cfg), true, "");
}

/**
 * Save every refreshed token to a file (`oauth.save`: owner-only, replaced
 * atomically).
 *
 * @param c {Client} the client
 * @param path {string} the token file; "" for none
 * @return {Client} the client
 */
export func withTokenFile(c as Client, path as string) as Client {
    def out as Client init $c;
    $out.tokenFile = $path;
    return $out;
}

/**
 * Talk to another Graph endpoint: a national cloud, or a test server.
 *
 * @param c {Client} the client
 * @param url {string} the base URL, with its version (`https://graph.microsoft.us/v1.0`); `http://`
 *   only to this machine
 * @return {Client} the client
 * @throws {OneDriveError} kind "onedrive" for a URL that is not https, has a query, or a user part
 */
export func withGraphUrl(c as Client, url as string) as Client {
    def base as string init $url;
    while (strings.endsWith($base, "/")) {
        $base = $base[0..len($base) - 1];
    }
    if (not urlOk($base) or strings.contains($base, "?")) {
        fail("the Graph URL is https:// (http:// only to this machine) without a query, got " +
            shownUrl($url));
    }
    def out as Client init $c;
    $out.graphUrl = $base;
    return $out;
}

/**
 * Set timeouts, caps and retries.
 *
 * @param c {Client} the client
 * @param options {Options} the settings
 * @return {Client} the client
 * @throws {OneDriveError} kind "onedrive" for a negative field
 */
export func withOptions(c as Client, options as Options) as Client {
    def fields as map of string to int init {
        "timeoutMs": $options.timeoutMs,
        "replyLimit": $options.replyLimit,
        "maxPages": $options.maxPages,
        "maxAttempts": $options.maxAttempts,
        "retryDeadlineMs": $options.retryDeadlineMs,
        "backoffMs": $options.backoffMs
    };
    for (def k in $fields) {
        if ($fields[$k] < 0) {
            fail("Options." + $k + " is 0 (the default) or more, got " +
                convert.toString($fields[$k]));
        }
    }
    def out as Client init $c;
    $out.options = $options;
    return $out;
}

/**
 * Work on the signed-in user's own drive, `/me/drive` (the default of a
 * user client).
 *
 * @param c {Client} the client
 * @return {Client} the client
 * @throws {OneDriveError} kind "onedrive" for an application client, which has no `/me`
 */
export func withMyDrive(c as Client) as Client {
    if ($c.appOnly) {
        fail("an application client has no /me drive");
    }
    def out as Client init $c;
    $out.drive = "/me/drive";
    return $out;
}

/**
 * Work on a drive by id (`/drives/<id>`): a document library, or another
 * user's drive.
 *
 * @param c {Client} the client
 * @param driveId {string} the drive id
 * @return {Client} the client
 * @throws {OneDriveError} kind "onedrive" for a bad id
 */
export func withDrive(c as Client, driveId as string) as Client {
    def out as Client init $c;
    $out.drive = "/drives/" + checkId($driveId, "drive id");
    return $out;
}

/**
 * Work on a user's OneDrive (`/users/<id>/drive`).
 *
 * @param c {Client} the client
 * @param userId {string} the user's object id or user principal name
 * @return {Client} the client
 * @throws {OneDriveError} kind "onedrive" for a bad id
 */
export func withUserDrive(c as Client, userId as string) as Client {
    def out as Client init $c;
    $out.drive = "/users/" + checkId($userId, "user id") + "/drive";
    return $out;
}

/**
 * Work on a SharePoint site's default document library
 * (`/sites/<id>/drive`).
 *
 * @param c {Client} the client
 * @param siteId {string} the site id (`host,site-guid,web-guid`)
 * @return {Client} the client
 * @throws {OneDriveError} kind "onedrive" for a bad id
 */
export func withSiteDrive(c as Client, siteId as string) as Client {
    def out as Client init $c;
    $out.drive = "/sites/" + checkId($siteId, "site id") + "/drive";
    return $out;
}

# --- tokens ------------------------------------------------------------------

# pointerTo is the JSON Pointer of a key under a pointer.
func pointerTo(base as string, key as string) {
    return $base + "/" + strings.replace(strings.replace($key, "~", "~0"), "/", "~1");
}

# tokenOf rebuilds the token the store holds (written by json.encode).
func tokenOf(text as string) {
    def v as json.Value init json.decode($text);
    def extra as map of string to string init {};
    for (def k in json.keys($v, "/extra")) {
        $extra[$k] = json.asString($v, pointerTo("/extra", $k));
    }
    return oauth.Token{
        accessToken: json.asString($v, "/accessToken"),
        tokenType: json.asString($v, "/tokenType"),
        refreshToken: json.asString($v, "/refreshToken"),
        scope: json.asString($v, "/scope"),
        expiresAt: json.asInt($v, "/expiresAt"),
        idToken: json.asString($v, "/idToken"),
        extra: $extra
    };
}

/**
 * The client's current token, as last refreshed: to save it yourself.
 *
 * @param c {Client} the client
 * @return {oauth.Token} the token
 */
export func token(c as Client) as oauth.Token {
    return tokenOf(kv.get($c.tokens, TOKEN_KEY));
}

# renewed gets a new token (refresh, or client credentials for an application),
# stores it and saves it to the token file.
func renewed(c as Client) {
    def t as oauth.Token init token($c);
    def fresh as oauth.Token;
    if ($c.appOnly) {
        $fresh = oauth.clientCredentials($c.config);
    } elseif ($t.refreshToken != "") {
        $fresh = oauth.refresh($c.config, $t.refreshToken);
    } else {
        fail("the access token expired and there is no refresh token: sign in again");
    }
    kv.set($c.tokens, TOKEN_KEY, json.encode(checkToken($fresh)), 0);
    if ($c.tokenFile != "") {
        oauth.save($c.tokenFile, $fresh);
    }
    return $fresh;
}

# canRenew reports whether the client can get a new token.
func canRenew(c as Client) {
    if ($c.appOnly) {
        return true;
    }
    def t as oauth.Token init token($c);
    return $t.refreshToken != "";
}

# bearer is the Authorization value, the token renewed first when expired.
func bearer(c as Client) {
    def t as oauth.Token init token($c);
    if (oauth.isExpired($t)) {
        $t = renewed($c);
    }
    return "Bearer " + $t.accessToken;
}

# --- transport -----------------------------------------------------------------

# setting resolves an Options number: 0 is the default.
func setting(value as int, fallback as int) {
    if ($value == 0) {
        return $fallback;
    }
    return $value;
}

# httpOptions are the http settings of one request.
func httpOptions(c as Client, maxBytes as int) {
    return http.Options{
        timeoutMs: $c.options.timeoutMs,
        maxBytes: $maxBytes,
        tlsOptions: $c.options.tlsOptions
    };
}

# nowMs is the time in milliseconds.
func nowMs() {
    return time.unixMilliseconds(time.now());
}

# driveRoute is the client's drive route, refused when an application client
# has not chosen one.
func driveRoute(c as Client) {
    if ($c.drive == "") {
        fail("an application client has no /me drive: choose one with withDrive, " +
            "withUserDrive or withSiteDrive");
    }
    return $c.drive;
}

# apiUrl is the URL of a route, refused when the base URL would send the
# token in the clear.
func apiUrl(c as Client, route as string) {
    if (not urlOk($c.graphUrl)) {
        fail("the Graph URL is not https (http only to this machine): " + shownUrl($c.graphUrl));
    }
    return $c.graphUrl + $route;
}

# sameApi checks that a link from the service (a next page, a delta link)
# stays under the Graph base URL, where the token may go.
func sameApi(c as Client, link as string, what as string) {
    if (not strings.startsWith($link, $c.graphUrl + "/") or not urlOk($link)) {
        fail("the " + $what + " is not under the Graph URL: " + shown($link));
    }
    return $link;
}

# routeOf is a URL under the Graph base as a route, for messages.
func routeOf(c as Client, url as string) {
    if (strings.startsWith($url, $c.graphUrl)) {
        return $url[len($c.graphUrl)..];
    }
    return $url;
}

# backoffMs is the wait before retry `tries` (1 for the first) without a
# Retry-After: the base doubled per retry, at most MAX_BACKOFF_MS.
func backoffMs(c as Client, tries as int) {
    def wait as int init setting($c.options.backoffMs, BACKOFF_MS);
    def k as int init 1;
    while ($k < $tries and $wait < MAX_BACKOFF_MS) {
        $wait = $wait * 2;
        $k = $k + 1;
    }
    if ($wait > MAX_BACKOFF_MS) {
        return MAX_BACKOFF_MS;
    }
    return $wait;
}

# retryWait is how long to wait before trying again after `tries` attempts
# that began at `started`, or -1 when the attempts or the deadline are spent.
# The service's Retry-After wins over the backoff.
func retryWait(c as Client, headers as map of string to string, tries as int, started as int) {
    if ($tries >= setting($c.options.maxAttempts, MAX_ATTEMPTS)) {
        return -1;
    }
    def wait as int init backoffMs($c, $tries);
    if (hasRetryAfter($headers)) {
        $wait = retryAfterMs($headers);
    }
    def deadline as int init setting($c.options.retryDeadlineMs, RETRY_DEADLINE_MS);
    if ($deadline != math.MAX_INT and nowMs() - $started + $wait > $deadline) {
        return -1;
    }
    return $wait;
}

# sleepMs waits.
func sleepMs(ms as int) {
    if ($ms > 0) {
        time.sleep(time.fromMilliseconds($ms));
    }
}

# textReply decodes a reply body: a success must be UTF-8, a refusal that is
# not reads as "".
func textReply(what as string, status as int, headers as map of string to string, body as bytes) {
    def text as string init "";
    try {
        $text = encoding.decode("utf-8", $body);
    } catch (e) {
        if ($status >= 200 and $status < 300) {
            fail($what + ": the reply is not UTF-8");
        }
        $text = "";
    }
    return Reply{status: $status, headers: $headers, body: $text};
}

# once sends one request and returns its reply, whatever the status.
func once(
    c as Client,
    method as string,
    url as string,
    headers as map of string to string,
    body as Body,
    maxBytes as int,
    what as string) {
    def r as Reply;
    try {
        def b as http.BytesResponse init http.sendBytes(
            $method,
            $url,
            $headers,
            $body.data,
            httpOptions($c, $maxBytes));
        $r = textReply($what, $b.status, $b.headers, $b.body);
    } catch (e) {
        if (passesOn($e.kind) or $e.kind == ERROR_KIND) {
            throw $e;
        }
        transport($what, $e.kind, $e.message);
    }
    return $r;
}

# send sends a request until it is not throttled: a 429 or 503 is retried
# within the client's attempts and deadline. With `auth`, the token goes in
# the Authorization header, renewed when expired, and once more after a 401.
func send(
    c as Client,
    method as string,
    url as string,
    headers as map of string to string,
    body as Body,
    auth as bool,
    what as string) {
    def started as int init nowMs();
    def tries as int init 0;
    def renewedOnce as bool init false;
    def cap as int init setting($c.options.replyLimit, REPLY_LIMIT);
    def r as Reply;
    while (true) {
        def h as map of string to string init $headers;
        if ($auth) {
            $h["Authorization"] = bearer($c);
        }
        $r = once($c, $method, $url, $h, $body, $cap, $what);
        $tries = $tries + 1;
        if ($r.status == 401 and $auth and not $renewedOnce and canRenew($c)) {
            renewed($c);
            $renewedOnce = true;
            continue;
        }
        if ($r.status == 429 or $r.status == 503) {
            def wait as int init retryWait($c, $r.headers, $tries, $started);
            if ($wait >= 0) {
                sleepMs($wait);
                continue;
            }
        }
        break;
    }
    return $r;
}

# noBody is an empty request body.
func noBody() {
    def none as bytes;
    return Body{data: $none};
}

# jsonBody is a JSON request body.
func jsonBody(v as json.Value) {
    return Body{data: encoding.encode("utf-8", json.encode($v))};
}

# decoded parses a reply's JSON; JSON null for an empty body.
func decoded(body as string, what as string) {
    def v as json.Value init json.decode("null");
    if (strings.trim($body) == "") {
        return $v;
    }
    try {
        $v = json.decode($body);
    } catch (e) {
        if ($e.kind == "limit") {
            throw $e;
        }
        fail($what + ": the reply is not JSON");
    }
    return $v;
}

# exchange sends an authenticated request to a URL under the Graph base and
# returns the reply, a status other than 2xx refused.
func exchange(c as Client, method as string, url as string, body as Body, what as string) {
    def headers as map of string to string init {"Accept": "application/json"};
    if (len($body.data) > 0) {
        $headers["Content-Type"] = "application/json";
    }
    def r as Reply init send($c, $method, $url, $headers, $body, true, $what);
    if ($r.status < 200 or $r.status > 299) {
        refused($what, $r);
    }
    return $r;
}

# api sends an authenticated request to a route and decodes the reply.
func api(c as Client, method as string, route as string, body as Body) {
    def what as string init said($method, $route);
    def r as Reply init exchange($c, $method, apiUrl($c, $route), $body, $what);
    return decoded($r.body, $what);
}

# expectMap refuses a reply that is not a JSON object.
func expectMap(v as json.Value, what as string) {
    if (json.typeOf($v) != "map") {
        fail($what + ": the reply is not a JSON object");
    }
    return $v;
}

/**
 * Call any Graph endpoint with the client's token.
 *
 * @param c {Client} the client
 * @param method {string} `GET`, `POST`, `PUT`, `PATCH` or `DELETE`
 * @param route {string} the path under the Graph base URL, query included (`/me/drive/recent`)
 * @param body {string} the JSON body; "" for none
 * @return {json.Value} the reply; JSON null when it is empty
 * @throws {OneDriveError} kind "onedrive" for a bad route or a refused request; kind "limit" for a
 *   reply over the cap
 * @example
 *   def recent as json.Value init onedrive.call($c, "GET", "/me/drive/recent", "");
 */
export func call(c as Client, method as string, route as string, body as string) as json.Value {
    def verb as string init strings.upper($method);
    if (not lists.contains(["GET", "POST", "PUT", "PATCH", "DELETE"], $verb)) {
        fail("the method is GET, POST, PUT, PATCH or DELETE, got " + shown($method));
    }
    if (not strings.startsWith($route, "/") or regex.matches('[\x00-\x20\x7f-\x9f#]', $route)) {
        fail("a route starts with / and holds no space, # or control character: " + shown($route));
    }
    def b as Body init noBody();
    if ($body != "") {
        $b = Body{data: encoding.encode("utf-8", $body)};
    }
    return api($c, $verb, $route, $b);
}

# --- JSON accessors ----------------------------------------------------------------

# text reads an optional string: "" when absent or null, refused when another type.
func text(v as json.Value, ptr as string, what as string) {
    def t as string init json.typeOf($v, $ptr);
    if ($t == "missing" or $t == "null") {
        return "";
    }
    if ($t != "string") {
        fail($what + ": " + $ptr + " is not a string");
    }
    return json.asString($v, $ptr);
}

# number reads an optional non-negative int: 0 when absent or null.
func number(v as json.Value, ptr as string, what as string) {
    def t as string init json.typeOf($v, $ptr);
    if ($t == "missing" or $t == "null") {
        return 0;
    }
    if ($t != "int") {
        fail($what + ": " + $ptr + " is not an integer");
    }
    def n as int init 0;
    try {
        $n = json.asInt($v, $ptr);
    } catch (e) {
        if ($e.kind != "json") {
            throw $e;
        }
        fail($what + ": " + $ptr + " is out of range");
    }
    if ($n < 0) {
        fail($what + ": " + $ptr + " is negative");
    }
    return $n;
}

# flag reads an optional bool: false when absent or null.
func flag(v as json.Value, ptr as string, what as string) {
    def t as string init json.typeOf($v, $ptr);
    if ($t == "missing" or $t == "null") {
        return false;
    }
    if ($t != "bool") {
        fail($what + ": " + $ptr + " is not a boolean");
    }
    return json.asBool($v, $ptr);
}

# facet reports whether an optional object is there; another type is refused.
func facet(v as json.Value, ptr as string, what as string) {
    def t as string init json.typeOf($v, $ptr);
    if ($t == "missing" or $t == "null") {
        return false;
    }
    if ($t != "map") {
        fail($what + ": " + $ptr + " is not an object");
    }
    return true;
}

# required reads a string that must be there and not be empty.
func required(v as json.Value, ptr as string, what as string) {
    if (json.typeOf($v, $ptr) != "string" or json.asString($v, $ptr) == "") {
        fail($what + ": the reply has no " + $ptr);
    }
    return json.asString($v, $ptr);
}

# pathFrom builds an item's path from its parent's `/drive/root:/a/b` path.
func pathFrom(parentPath as string, name as string) {
    def k as int init strings.indexOf($parentPath, "root:");
    if ($k < 0 or $name == "") {
        return "";
    }
    def dir as string init $parentPath[$k + 5..];
    if ($dir == "" or $dir == "/") {
        return "/" + $name;
    }
    return $dir + "/" + $name;
}

# itemFrom builds an Item from a driveItem object. An id is required, and a
# name unless the item is deleted (a delta's deleted items may have none).
func itemFrom(v as json.Value, what as string) {
    if (json.typeOf($v) != "map") {
        fail($what + ": an item is not a JSON object");
    }
    def id as string init required($v, "/id", $what);
    checkId($id, "item id from the service");
    def deleted as bool init facet($v, "/deleted", $what);
    def name as string init text($v, "/name", $what);
    if ($name == "" and not $deleted) {
        fail($what + ": the item " + shown($id) + " has no name");
    }
    def isFolder as bool init facet($v, "/folder", $what);
    def isFile as bool init facet($v, "/file", $what);
    if ($isFolder and $isFile) {
        fail($what + ": the item " + shown($id) + " is a file and a folder");
    }
    facet($v, "/parentReference", $what);
    def path as string init pathFrom(text($v, "/parentReference/path", $what), $name);
    if (facet($v, "/root", $what)) {
        $path = "/";
    }
    return Item{
        id: $id,
        name: $name,
        path: $path,
        size: number($v, "/size", $what),
        isFolder: $isFolder,
        childCount: number($v, "/folder/childCount", $what),
        mimeType: text($v, "/file/mimeType", $what),
        eTag: text($v, "/eTag", $what),
        cTag: text($v, "/cTag", $what),
        created: text($v, "/createdDateTime", $what),
        modified: text($v, "/lastModifiedDateTime", $what),
        webUrl: text($v, "/webUrl", $what),
        driveId: text($v, "/parentReference/driveId", $what),
        parentId: text($v, "/parentReference/id", $what),
        quickXorHash: text($v, "/file/hashes/quickXorHash", $what),
        sha1Hash: text($v, "/file/hashes/sha1Hash", $what),
        sha256Hash: text($v, "/file/hashes/sha256Hash", $what),
        deleted: $deleted
    };
}

# --- paging --------------------------------------------------------------------------

# pageFrom reads one page of a collection: `value`, and the next or delta link.
func pageFrom(c as Client, v as json.Value, what as string) {
    expectMap($v, $what);
    if (json.typeOf($v, "/value") != "list") {
        fail($what + ": the reply has no value list");
    }
    def items as list of Item init [];
    for (def k in 0..json.length($v, "/value")) {
        $items[] = itemFrom(json.get($v, "/value/" + convert.toString($k)), $what);
    }
    def next as string init text($v, "/@odata.nextLink", $what);
    def deltaLink as string init text($v, "/@odata.deltaLink", $what);
    if ($next != "" and $deltaLink != "") {
        fail($what + ": the page has both a next link and a delta link");
    }
    if ($next != "") {
        sameApi($c, $next, "next page link");
    }
    if ($deltaLink != "") {
        sameApi($c, $deltaLink, "delta link");
    }
    return Page{items: $items, nextLink: $next, deltaLink: $deltaLink};
}

# pageCap is the most pages one listing follows.
func pageCap(c as Client) {
    return setting($c.options.maxPages, MAX_PAGES);
}

# tooManyPages throws the "limit" of a listing past its page cap.
func tooManyPages(what as string, most as int) {
    throw Error{
        kind: "limit",
        message: "onedrive: " + $what + ": more than " + convert.toString($most) + " pages"
    };
}

# listAll follows a collection's next links and returns every item.
func listAll(c as Client, route as string) {
    def what as string init said("GET", $route);
    def url as string init apiUrl($c, $route);
    def items as list of Item init [];
    def pages as int init 0;
    while ($url != "") {
        $pages = $pages + 1;
        if ($pages > pageCap($c)) {
            tooManyPages($what, pageCap($c));
        }
        def page as string init said("GET", routeOf($c, $url));
        def r as Reply init exchange($c, "GET", $url, noBody(), $page);
        def p as Page init pageFrom($c, decoded($r.body, $page), $page);
        for (def it in $p.items) {
            $items[] = $it;
        }
        $url = $p.nextLink;
    }
    return $items;
}

# valuesOf follows a collection's next links and returns its raw entries.
func valuesOf(c as Client, route as string) {
    def url as string init apiUrl($c, $route);
    def out as list of json.Value init [];
    def pages as int init 0;
    while ($url != "") {
        def what as string init said("GET", routeOf($c, $url));
        $pages = $pages + 1;
        if ($pages > pageCap($c)) {
            tooManyPages(said("GET", $route), pageCap($c));
        }
        def r as Reply init exchange($c, "GET", $url, noBody(), $what);
        def v as json.Value init expectMap(decoded($r.body, $what), $what);
        if (json.typeOf($v, "/value") != "list") {
            fail($what + ": the reply has no value list");
        }
        for (def k in 0..json.length($v, "/value")) {
            $out[] = json.get($v, "/value/" + convert.toString($k));
        }
        $url = text($v, "/@odata.nextLink", $what);
        if ($url != "") {
            sameApi($c, $url, "next page link");
        }
    }
    return $out;
}

# --- items --------------------------------------------------------------------------

# itemRoute is the route of an item reference plus a suffix (`/children`, ...):
# `<drive>/root`, `<drive>/root:/a/b` (`:` before a suffix) or
# `<drive>/items/<id>`.
func itemRoute(c as Client, ref as string, suffix as string) {
    def drive as string init driveRoute($c);
    checkRef($ref);
    if ($ref == "/") {
        return $drive + "/root" + $suffix;
    }
    if (strings.startsWith($ref, "/")) {
        if ($suffix == "") {
            return $drive + "/root:" + encodedPath($ref);
        }
        return $drive + "/root:" + encodedPath($ref) + ":" + $suffix;
    }
    return $drive + "/items/" + $ref + $suffix;
}

/**
 * The drive: its id, type, owner and quota.
 *
 * @param c {Client} the client
 * @return {Drive} the drive
 * @throws {OneDriveError} kind "onedrive" when the request is refused or the reply is malformed
 */
export func drive(c as Client) as Drive {
    def route as string init driveRoute($c);
    def what as string init said("GET", $route);
    def v as json.Value init expectMap(api($c, "GET", $route, noBody()), $what);
    def owner as string init text($v, "/owner/user/displayName", $what);
    if ($owner == "") {
        $owner = text($v, "/owner/group/displayName", $what);
    }
    return Drive{
        id: required($v, "/id", $what),
        driveType: text($v, "/driveType", $what),
        owner: $owner,
        quotaTotal: number($v, "/quota/total", $what),
        quotaUsed: number($v, "/quota/used", $what),
        quotaRemaining: number($v, "/quota/remaining", $what),
        quotaState: text($v, "/quota/state", $what)
    };
}

/**
 * One file or folder.
 *
 * @param c {Client} the client
 * @param ref {string} a path (`/Documents/a.txt`, `/` for the root) or an item id
 * @return {Item} the item
 * @throws {OneDriveError} kind "onedrive" for a bad reference, a refused request (404
 *   `itemNotFound`) or a malformed reply
 */
export func item(c as Client, ref as string) as Item {
    def route as string init itemRoute($c, $ref, "");
    return itemFrom(api($c, "GET", $route, noBody()), said("GET", $route));
}

# probe gets an item, a 404 `itemNotFound` read as missing (JSON null);
# another 404 (another code, no JSON) is refused.
func probe(c as Client, ref as string) {
    def route as string init itemRoute($c, $ref, "");
    def what as string init said("GET", $route);
    def r as Reply init send(
        $c,
        "GET",
        apiUrl($c, $route),
        {"Accept": "application/json"},
        noBody(),
        true,
        $what);
    def g as map of string to string init graphError($r.body);
    if ($r.status == 404 and $g["code"] == "itemNotFound") {
        return json.decode("null");
    }
    if ($r.status < 200 or $r.status > 299) {
        refused($what, $r);
    }
    return expectMap(decoded($r.body, $what), $what);
}

/**
 * Whether an item exists: false on a 404 with Graph's `itemNotFound` code.
 * Any other refusal throws.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id
 * @return {bool} whether it exists
 * @throws {OneDriveError} kind "onedrive" for a bad reference or another refusal
 */
export func exists(c as Client, ref as string) as bool {
    return json.typeOf(probe($c, $ref)) != "null";
}

/**
 * The items in a folder, every page (at most `Options.maxPages`).
 *
 * @param c {Client} the client
 * @param ref {string} the folder: a path or an item id
 * @return {list of Item} its children
 * @throws {Error} kind "limit" past the page cap
 * @throws {OneDriveError} kind "onedrive" when refused or for a malformed page or a next link off
 *   the Graph URL
 */
export func children(c as Client, ref as string) as list of Item {
    return listAll($c, itemRoute($c, $ref, "/children"));
}

/**
 * Make a folder in an existing folder. A taken name is refused (409
 * `nameAlreadyExists`).
 *
 * @param c {Client} the client
 * @param parent {string} the folder to make it in: a path or an item id
 * @param name {string} the new folder's name
 * @return {Item} the new folder
 * @throws {OneDriveError} kind "onedrive" for a bad name or a refused request
 */
export func mkdir(c as Client, parent as string, name as string) as Item {
    checkName($name);
    def route as string init itemRoute($c, $parent, "/children");
    def body as json.Value init json.map();
    $body = json.set($body, "/name", $name);
    $body = json.set($body, "/folder", json.map());
    $body = json.set($body, "/@microsoft.graph.conflictBehavior", "fail");
    return itemFrom(api($c, "POST", $route, jsonBody($body)), said("POST", $route));
}

/**
 * Make a folder and its missing parents. One request when it exists;
 * otherwise one per path probed from the bottom up to the first existing
 * folder, and one per folder made.
 *
 * @param c {Client} the client
 * @param path {string} the folder's path
 * @return {Item} the folder
 * @throws {OneDriveError} kind "onedrive" for a bad path, a file in the way, or a refused request
 */
export func mkdirAll(c as Client, path as string) as Item {
    if (not strings.startsWith($path, "/")) {
        fail("mkdirAll takes a path, got " + shown($path));
    }
    checkPath($path);
    def found as json.Value init probe($c, $path);
    if (json.typeOf($found) != "null") {
        def it as Item init itemFrom($found, said("GET", itemRoute($c, $path, "")));
        if (not $it.isFolder) {
            fail("mkdirAll: " + shown($path) + " is a file");
        }
        return $it;
    }
    def parent as Item init mkdirAll($c, parentOf($path));
    return mkdir($c, $parent.id, nameOf($path));
}

/**
 * Rename an item in place.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id; not the root
 * @param name {string} the new name
 * @return {Item} the renamed item
 * @throws {OneDriveError} kind "onedrive" for a bad name or a refused request
 */
export func rename(c as Client, ref as string, name as string) as Item {
    if ($ref == "/") {
        fail("the root cannot be renamed");
    }
    checkName($name);
    def route as string init itemRoute($c, $ref, "");
    def body as json.Value init json.map();
    $body = json.set($body, "/name", $name);
    return itemFrom(api($c, "PATCH", $route, jsonBody($body)), said("PATCH", $route));
}

# folderOf resolves a destination folder to its item (one request).
func folderOf(c as Client, ref as string) {
    def it as Item init item($c, $ref);
    if (not $it.isFolder) {
        fail("the destination " + shown($ref) + " is not a folder");
    }
    return $it;
}

/**
 * Move an item to another folder in the same drive, optionally renaming it.
 * A destination given by path is looked up first (one more request).
 *
 * @param c {Client} the client
 * @param ref {string} the item: a path or an item id; not the root
 * @param parent {string} the destination folder: a path or an item id
 * @param name {string} the new name; "" to keep it
 * @return {Item} the moved item
 * @throws {OneDriveError} kind "onedrive" for a bad reference or name, a destination that is not a
 *   folder, or a refused request
 */
export func move(c as Client, ref as string, parent as string, name as string) as Item {
    if ($ref == "/") {
        fail("the root cannot be moved");
    }
    def route as string init itemRoute($c, $ref, "");
    if ($name != "") {
        checkName($name);
    }
    def dest as string init $parent;
    if (strings.startsWith($parent, "/")) {
        def folder as Item init folderOf($c, $parent);
        $dest = $folder.id;
    } else {
        checkId($parent, "folder id");
    }
    def body as json.Value init json.map();
    $body = json.set($body, "/parentReference", json.map({"id": $dest}));
    if ($name != "") {
        $body = json.set($body, "/name", $name);
    }
    return itemFrom(api($c, "PATCH", $route, jsonBody($body)), said("PATCH", $route));
}

/**
 * Start copying an item into a folder, also on another drive. Graph copies
 * in the background: the result is a monitor URL for `copyStatus` and
 * `waitCopy`. The destination folder is looked up first (one request).
 *
 * @param c {Client} the client
 * @param ref {string} the item: a path or an item id
 * @param parent {string} the destination folder: a path or an item id
 * @param name {string} the copy's name; "" for the original's
 * @return {string} the monitor URL
 * @throws {OneDriveError} kind "onedrive" for a bad reference or name, a refused request, or a
 *   reply without a usable monitor URL
 */
export func copy(c as Client, ref as string, parent as string, name as string) as string {
    def route as string init itemRoute($c, $ref, "/copy");
    if ($name != "") {
        checkName($name);
    }
    def dest as Item init folderOf($c, $parent);
    def target as map of string to string init {"id": $dest.id};
    if ($dest.driveId != "") {
        $target = {"driveId": $dest.driveId, "id": $dest.id};
    }
    def body as json.Value init json.map();
    $body = json.set($body, "/parentReference", json.map($target));
    if ($name != "") {
        $body = json.set($body, "/name", $name);
    }
    def what as string init said("POST", $route);
    def r as Reply init exchange($c, "POST", apiUrl($c, $route), jsonBody($body), $what);
    def monitor as string init headerOf($r.headers, "location");
    if ($r.status != 202 or $monitor == "") {
        fail($what + ": expected 202 with a Location, got HTTP " + convert.toString($r.status));
    }
    if (not urlOk($monitor)) {
        fail($what + ": the monitor URL is not https");
    }
    return $monitor;
}

# idFromLocation is the item id in a `.../items/<id>` URL, "" when there is none.
func idFromLocation(loc as string) {
    def k as int init strings.lastIndexOf($loc, "/items/");
    if ($k < 0) {
        return "";
    }
    def rest as string init $loc[$k + 7..];
    def cut as list of string init strings.split($rest, "?");
    def segs as list of string init strings.split($cut[0], "/");
    if (not regex.matches(ID_PATTERN, $segs[0])) {
        return "";
    }
    return $segs[0];
}

# ifText is `prefix + s`, or "" when s is.
func ifText(prefix as string, s as string) {
    if ($s == "") {
        return "";
    }
    return $prefix + $s;
}

/**
 * Poll a copy once. The monitor URL is pre-authenticated: the token is not
 * sent with it.
 *
 * @param c {Client} the client
 * @param monitorUrl {string} the URL from `copy`
 * @return {CopyStatus} the state; a `failed` or `deleteFailed` copy throws instead
 * @throws {OneDriveError} kind "onedrive" for a failed copy (its Graph code when the monitor gives
 *   one), a refused poll or a malformed reply
 */
export func copyStatus(c as Client, monitorUrl as string) as CopyStatus {
    if (not urlOk($monitorUrl)) {
        fail("the monitor URL is not https");
    }
    def what as string init "GET copy monitor";
    def r as Reply init send(
        $c,
        "GET",
        $monitorUrl,
        {"Accept": "application/json"},
        noBody(),
        false,
        $what);
    if ($r.status == 303) {
        return CopyStatus{
            status: "completed",
            percent: 100.0,
            resourceId: idFromLocation(headerOf($r.headers, "location"))
        };
    }
    if ($r.status != 200 and $r.status != 202) {
        refused($what, $r);
    }
    def v as json.Value init expectMap(decoded($r.body, $what), $what);
    def status as string init required($v, "/status", $what);
    if (not lists.contains(COPY_STATES, $status)) {
        fail($what + ": unknown status " + shown($status));
    }
    if ($status == "failed" or $status == "deleteFailed") {
        def g as map of string to string init graphError($r.body);
        throw OneDriveError{
            kind: ERROR_KIND,
            message: "onedrive: " + $what + ": the copy " + $status + ifText(": ", $g["code"]),
            status: $r.status,
            code: $g["code"],
            requestId: headerOf($r.headers, "request-id"),
            retryAfter: 0
        };
    }
    def percent as float init 0.0;
    def t as string init json.typeOf($v, "/percentageComplete");
    if ($t == "int" or $t == "float") {
        $percent = json.asFloat($v, "/percentageComplete");
    } elseif ($t != "missing" and $t != "null") {
        fail($what + ": /percentageComplete is not a number");
    }
    if ($percent < 0.0 or $percent > 100.0) {
        fail($what + ": /percentageComplete is outside 0 to 100");
    }
    return CopyStatus{
        status: $status,
        percent: $percent,
        resourceId: text($v, "/resourceId", $what)
    };
}

/**
 * Wait for a copy to complete, polling every `COPY_INTERVAL_MS` for at most
 * `COPY_DEADLINE_MS`.
 *
 * @param c {Client} the client
 * @param monitorUrl {string} the URL from `copy`
 * @return {string} the new item's id ("" when the monitor does not name it)
 * @throws {Error} kind "timeout" past the deadline
 * @throws {OneDriveError} kind "onedrive" as `copyStatus`
 */
export func waitCopy(c as Client, monitorUrl as string) as string {
    def o as WaitOptions;
    return waitCopyWith($c, $monitorUrl, $o);
}

/**
 * `waitCopy` with its own deadline and poll interval.
 *
 * @param c {Client} the client
 * @param monitorUrl {string} the URL from `copy`
 * @param options {WaitOptions} the deadline and interval; 0 for the defaults
 * @return {string} the new item's id ("" when the monitor does not name it)
 * @throws {Error} kind "timeout" past the deadline
 * @throws {OneDriveError} kind "onedrive" as `copyStatus`, and for a negative option
 */
export func waitCopyWith(c as Client, monitorUrl as string, options as WaitOptions) as string {
    if ($options.deadlineMs < 0 or $options.intervalMs < 0) {
        fail("WaitOptions fields are 0 (the default) or more");
    }
    def deadline as int init setting($options.deadlineMs, COPY_DEADLINE_MS);
    def interval as int init setting($options.intervalMs, COPY_INTERVAL_MS);
    def started as int init nowMs();
    def s as CopyStatus init copyStatus($c, $monitorUrl);
    while ($s.status != "completed") {
        if ($deadline != math.MAX_INT and nowMs() - $started + $interval > $deadline) {
            throw Error{
                kind: "timeout",
                message: "onedrive: the copy did not complete within " +
                    convert.toString($deadline) +
                    " ms (" + $s.status + ")"
            };
        }
        sleepMs($interval);
        $s = copyStatus($c, $monitorUrl);
    }
    return $s.resourceId;
}

/**
 * Delete an item (to the recycle bin).
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id; not the root
 * @throws {OneDriveError} kind "onedrive" for a bad reference or a refused request
 */
export func remove(c as Client, ref as string) as null {
    if ($ref == "/") {
        fail("the root cannot be deleted");
    }
    def route as string init itemRoute($c, $ref, "");
    exchange($c, "DELETE", apiUrl($c, $route), noBody(), said("DELETE", $route));
    return;
}

/**
 * Search the drive for items whose name, metadata or content match, every
 * page (at most `Options.maxPages`).
 *
 * @param c {Client} the client
 * @param query {string} the search text
 * @return {list of Item} the matches
 * @throws {Error} kind "limit" past the page cap
 * @throws {OneDriveError} kind "onedrive" for an empty query or a refused request
 */
export func search(c as Client, query as string) as list of Item {
    if (strings.trim($query) == "" or regex.matches(CONTROL, $query) or len($query) > 1000) {
        fail("a search query is 1 to 1000 characters without control characters");
    }
    def q as string init uri.encode(strings.replace($query, "'", "''"));
    return listAll($c, driveRoute($c) + "/root/search(q='" + $q + "')");
}

# --- downloads -------------------------------------------------------------------------

# opened opens a streamed GET, retrying a throttled one and, with `auth`,
# renewing the token after a 401.
func opened(c as Client, url as string, auth as bool, maxBytes as int, what as string) {
    def started as int init nowMs();
    def tries as int init 0;
    def renewedOnce as bool init false;
    def s as http.Stream;
    while (true) {
        def h as map of string to string init {};
        if ($auth) {
            $h["Authorization"] = bearer($c);
        }
        try {
            $s = http.openStream("GET", $url, $h, "", httpOptions($c, $maxBytes));
        } catch (e) {
            if (passesOn($e.kind)) {
                throw $e;
            }
            transport($what, $e.kind, $e.message);
        }
        $tries = $tries + 1;
        if ($s.status == 401 and $auth and not $renewedOnce and canRenew($c)) {
            http.closeStream($s);
            renewed($c);
            $renewedOnce = true;
            continue;
        }
        if ($s.status == 429 or $s.status == 503) {
            def wait as int init retryWait($c, $s.headers, $tries, $started);
            if ($wait >= 0) {
                http.closeStream($s);
                sleepMs($wait);
                continue;
            }
        }
        break;
    }
    return $s;
}

# refusedStream reads up to ERROR_BODY_LIMIT of a refused stream's body and
# throws its OneDriveError.
func refusedStream(what as string, stream as http.Stream) {
    def s as http.Stream init $stream;
    def body as bytes;
    try {
        while (len($body) < ERROR_BODY_LIMIT) {
            def r as http.StreamRead init http.readStream($s);
            $s = $r.stream;
            if ($r.done) {
                break;
            }
            $body = binary.concat($body, $r.data);
        }
    } catch (e) {
        $body = $body[0..0];
    }
    http.closeStream($s);
    def text as string init "";
    try {
        $text = encoding.decode("utf-8", $body);
    } catch (e) {
        $text = "";
    }
    refused($what, Reply{status: $s.status, headers: $s.headers, body: $text});
}

# saveStream writes a stream's body to a temporary file beside `dest`, then
# renames it to `dest`; on any failure the temporary file is removed.
func saveStream(stream as http.Stream, dest as string, what as string) {
    def s as http.Stream init $stream;
    def tmp as string init "";
    try {
        $tmp = fs.makeTempFile(paths.dir($dest), ".onedrive-", ".part");
    } catch (e) {
        http.closeStream($s);
        throw $e;
    }
    def written as int init 0;
    try {
        def f as fs.File init fs.open($tmp, "write");
        defer fs.close($f);
        while (true) {
            def r as http.StreamRead init http.readStream($s);
            $s = $r.stream;
            if ($r.done) {
                break;
            }
            fs.writeBytes($f, $r.data);
            $written = $written + len($r.data);
        }
        fs.sync($f);
    } catch (e) {
        http.closeStream($s);
        if (fs.exists($tmp)) {
            fs.remove($tmp);
        }
        if (passesOn($e.kind)) {
            throw $e;
        }
        transport($what, $e.kind, $e.message);
    }
    try {
        fs.rename($tmp, $dest);
    } catch (e) {
        fs.remove($tmp);
        throw $e;
    }
    return $written;
}

# Fetched is an open content stream and the request its errors name.
def struct Fetched {
    stream as http.Stream,
    what as string
};

# fetched opens the content at a route: the authenticated request answers 302
# to a pre-authenticated URL, opened without the token. A refusal throws.
func fetched(c as Client, route as string, cap as int) {
    def what as string init said("GET", $route);
    def s as http.Stream init opened($c, apiUrl($c, $route), true, $cap, $what);
    if (lists.contains([301, 302, 303, 307, 308], $s.status)) {
        http.closeStream($s);
        def loc as string init headerOf($s.headers, "location");
        if (not urlOk($loc)) {
            fail($what + ": the download URL is missing or not https");
        }
        $what = "GET download URL";
        $s = opened($c, $loc, false, $cap, $what);
        if ($s.status >= 300 and $s.status <= 399) {
            http.closeStream($s);
            fail($what + ": redirected again (HTTP " + convert.toString($s.status) + ")");
        }
    }
    if ($s.status != 200) {
        refusedStream($what, $s);
    }
    return Fetched{stream: $s, what: $what};
}

# checkedCap refuses a negative DownloadOptions.maxBytes and resolves 0.
func checkedCap(options as DownloadOptions, fallback as int) {
    if ($options.maxBytes < 0) {
        fail("DownloadOptions.maxBytes is 0 (the default) or more, got " +
            convert.toString($options.maxBytes));
    }
    return setting($options.maxBytes, $fallback);
}

# fetchTo downloads the content at a route to a file.
func fetchTo(c as Client, route as string, dest as string, options as DownloadOptions) {
    def cap as int init checkedCap($options, DOWNLOAD_LIMIT);
    if ($dest == "" or strings.endsWith($dest, "/") or fs.isDir($dest) or
        not fs.isDir(paths.dir($dest))) {
        fail("the destination is a file in an existing folder: " + shown($dest));
    }
    def f as Fetched init fetched($c, $route, $cap);
    return saveStream($f.stream, $dest, $f.what);
}

# fetchBytes reads the content at a route into memory.
func fetchBytes(c as Client, route as string, options as DownloadOptions) {
    def cap as int init checkedCap($options, BYTES_LIMIT);
    def f as Fetched init fetched($c, $route, $cap);
    def s as http.Stream init $f.stream;
    def parts as list of bytes init [];
    try {
        while (true) {
            def r as http.StreamRead init http.readStream($s);
            $s = $r.stream;
            if ($r.done) {
                break;
            }
            $parts[] = $r.data;
        }
    } catch (e) {
        http.closeStream($s);
        if (passesOn($e.kind)) {
            throw $e;
        }
        transport($f.what, $e.kind, $e.message);
    }
    return binary.join($parts);
}

/**
 * Download a file to a local path, at most `DOWNLOAD_LIMIT` bytes. The body
 * is streamed to a temporary file beside `dest` (owner-only), which then
 * replaces `dest`; the token is never sent to the download host.
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @param dest {string} the local file to write; its folder must exist
 * @return {int} the bytes written
 * @throws {Error} kind "limit" for a file over the cap
 * @throws {OneDriveError} kind "onedrive" for a bad reference or destination, or a refused request
 */
export func download(c as Client, ref as string, dest as string) as int {
    def o as DownloadOptions;
    return downloadWith($c, $ref, $dest, $o);
}

/**
 * `download` with its own size cap.
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @param dest {string} the local file to write; its folder must exist
 * @param options {DownloadOptions} the cap
 * @return {int} the bytes written
 * @throws {Error} kind "limit" for a file over the cap
 * @throws {OneDriveError} kind "onedrive" for a bad reference, destination or option, or a refused
 *   request
 */
export func downloadWith(
    c as Client,
    ref as string,
    dest as string,
    options as DownloadOptions) as int {
    return fetchTo($c, itemRoute($c, $ref, "/content"), $dest, $options);
}

/**
 * Download a file into memory, at most `BYTES_LIMIT` bytes. As `download`,
 * the token is never sent to the download host.
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @return {bytes} the file's content
 * @throws {Error} kind "limit" for a file over the cap
 * @throws {OneDriveError} kind "onedrive" for a bad reference or a refused request
 */
export func downloadBytes(c as Client, ref as string) as bytes {
    def o as DownloadOptions;
    return downloadBytesWith($c, $ref, $o);
}

/**
 * `downloadBytes` with its own size cap; `maxBytes` 0 is `BYTES_LIMIT`.
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @param options {DownloadOptions} the cap
 * @return {bytes} the file's content
 * @throws {Error} kind "limit" for a file over the cap
 * @throws {OneDriveError} kind "onedrive" for a bad reference or option, or a refused request
 */
export func downloadBytesWith(c as Client, ref as string, options as DownloadOptions) as bytes {
    return fetchBytes($c, itemRoute($c, $ref, "/content"), $options);
}

# --- uploads ---------------------------------------------------------------------------

# fragmentOf resolves and checks UploadOptions.fragmentBytes.
func fragmentOf(options as UploadOptions) {
    def n as int init setting($options.fragmentBytes, DEFAULT_FRAGMENT);
    if ($n < 0 or $n % FRAGMENT_UNIT != 0 or $n > MAX_FRAGMENT) {
        fail("UploadOptions.fragmentBytes is a multiple of 327680 up to 62914560, got " +
            convert.toString($options.fragmentBytes));
    }
    return $n;
}

# uploadTarget checks an upload destination: a path, not the root.
func uploadTarget(dest as string) {
    if (not strings.startsWith($dest, "/") or $dest == "/") {
        fail("an upload goes to a file path, got " + shown($dest));
    }
    return checkPath($dest);
}

# simpleUpload sends a whole body in one PUT.
func simpleUpload(c as Client, dest as string, body as Body, conflict as string) {
    def route as string init itemRoute($c, uploadTarget($dest), "/content") +
        "?@microsoft.graph.conflictBehavior=" + checkConflict($conflict);
    def what as string init said("PUT", $route);
    def headers as map of string to string init {
        "Accept": "application/json",
        "Content-Type": "application/octet-stream"
    };
    def r as Reply init send($c, "PUT", apiUrl($c, $route), $headers, $body, true, $what);
    if ($r.status != 200 and $r.status != 201) {
        refused($what, $r);
    }
    return itemFrom(decoded($r.body, $what), $what);
}

/**
 * Upload bytes in a single PUT, at most `SIMPLE_UPLOAD_LIMIT`. The folder
 * must exist; a taken name is refused.
 *
 * @param c {Client} the client
 * @param data {bytes} the content
 * @param dest {string} the file's path
 * @return {Item} the new file
 * @throws {OneDriveError} kind "onedrive" for a bad path, data over the limit or a refused request
 */
export func putBytes(c as Client, data as bytes, dest as string) as Item {
    def o as UploadOptions;
    return putBytesWith($c, $data, $dest, $o);
}

/**
 * `putBytes` with a conflict behaviour (`fragmentBytes` and `useSession`
 * are not used).
 *
 * @param c {Client} the client
 * @param data {bytes} the content
 * @param dest {string} the file's path
 * @param options {UploadOptions} the conflict behaviour
 * @return {Item} the file
 * @throws {OneDriveError} kind "onedrive" for a bad path or option, data over the limit or a
 *   refused request
 */
export func putBytesWith(
    c as Client,
    data as bytes,
    dest as string,
    options as UploadOptions) as Item {
    if (len($data) > SIMPLE_UPLOAD_LIMIT) {
        fail("putBytes takes at most 4194304 bytes; upload a larger file from disk");
    }
    return simpleUpload($c, $dest, Body{data: $data}, $options.conflict);
}

# sessionFrom reads an upload session object; `uploadUrl` "" takes the URL
# from the reply.
func sessionFrom(v as json.Value, what as string, uploadUrl as string) {
    expectMap($v, $what);
    def url as string init $uploadUrl;
    if ($url == "") {
        $url = required($v, "/uploadUrl", $what);
        if (not urlOk($url)) {
            fail($what + ": the upload URL is not https");
        }
    }
    def ranges as list of string init [];
    def t as string init json.typeOf($v, "/nextExpectedRanges");
    if ($t == "list") {
        for (def k in 0..json.length($v, "/nextExpectedRanges")) {
            def p as string init "/nextExpectedRanges/" + convert.toString($k);
            if (json.typeOf($v, $p) != "string" or
                not regex.matches(RANGE_PATTERN, json.asString($v, $p))) {
                fail($what + ": a next expected range is not start-[end]");
            }
            $ranges[] = json.asString($v, $p);
        }
    } elseif ($t != "missing" and $t != "null") {
        fail($what + ": /nextExpectedRanges is not a list");
    }
    return UploadSession{
        uploadUrl: $url,
        expiration: text($v, "/expirationDateTime", $what),
        nextRanges: $ranges
    };
}

/**
 * Open an upload session for a file. Fragments then go to its
 * pre-authenticated `uploadUrl` (`resume`); `uploadWith` does it all.
 *
 * @param c {Client} the client
 * @param dest {string} the file's path; the folder must exist
 * @param options {UploadOptions} the conflict behaviour
 * @return {UploadSession} the session; `nextRanges` is `["0-"]` when Graph sends none
 * @throws {OneDriveError} kind "onedrive" for a bad path or option, a refused request or a
 *   malformed reply
 */
export func createSession(c as Client, dest as string, options as UploadOptions) as UploadSession {
    def route as string init itemRoute($c, uploadTarget($dest), "/createUploadSession");
    def body as json.Value init json.map();
    $body = json.set(
        $body,
        "/item",
        json.map({"@microsoft.graph.conflictBehavior": checkConflict($options.conflict)}));
    def what as string init said("POST", $route);
    def s as UploadSession init sessionFrom(api($c, "POST", $route, jsonBody($body)), $what, "");
    if (len($s.nextRanges) == 0) {
        $s.nextRanges = ["0-"];
    }
    return $s;
}

/**
 * Ask an upload session which ranges it still expects. The upload URL is
 * pre-authenticated: the token is not sent.
 *
 * @param c {Client} the client
 * @param session {UploadSession} the session
 * @return {UploadSession} the session with its current `nextRanges`
 * @throws {OneDriveError} kind "onedrive" for a refused request (404 once the session expired) or a
 *   malformed reply
 */
export func sessionStatus(c as Client, session as UploadSession) as UploadSession {
    if (not urlOk($session.uploadUrl)) {
        fail("the upload URL is not https");
    }
    def what as string init "GET upload session";
    def r as Reply init send(
        $c,
        "GET",
        $session.uploadUrl,
        {"Accept": "application/json"},
        noBody(),
        false,
        $what);
    if ($r.status != 200) {
        refused($what, $r);
    }
    return sessionFrom(decoded($r.body, $what), $what, $session.uploadUrl);
}

/**
 * Cancel an upload session: the service drops the fragments it holds.
 *
 * @param c {Client} the client
 * @param session {UploadSession} the session
 * @throws {OneDriveError} kind "onedrive" for a refused request
 */
export func cancelSession(c as Client, session as UploadSession) as null {
    if (not urlOk($session.uploadUrl)) {
        fail("the upload URL is not https");
    }
    def what as string init "DELETE upload session";
    def r as Reply init send($c, "DELETE", $session.uploadUrl, {}, noBody(), false, $what);
    if ($r.status != 204 and $r.status != 200) {
        refused($what, $r);
    }
    return;
}

# nextRange is the start and end (exclusive) of the next fragment: from the
# start of the first expected range, at most `fragment` bytes.
func nextRange(s as UploadSession, size as int, fragment as int) {
    if (len($s.nextRanges) == 0) {
        fail("upload session: the service expects no range but did not finish the file");
    }
    def parts as list of string init strings.split($s.nextRanges[0], "-");
    def start as int init convert.toInt($parts[0]);
    def end as int init $size;
    if ($parts[1] != "") {
        $end = convert.toInt($parts[1]) + 1;
    }
    if ($start >= $size or $end > $size or $end <= $start) {
        fail("upload session: the expected range " + shown($s.nextRanges[0]) + " is outside the " +
            convert.toString($size) + "-byte file");
    }
    if ($end - $start > $fragment) {
        $end = $start + $fragment;
    }
    return [$start, $end];
}

# fragmentRetryable reports whether a fragment's refusal is worth a status
# check and another try.
func fragmentRetryable(status as int) {
    return $status == 416 or $status == 429 or ($status >= 500 and $status <= 599);
}

# sendSession sends a file's remaining fragments. A fragment that fails
# (throttled, a server error, a transport error, 416) is followed by a status
# request and sent again from the range the service expects, within the
# client's attempts; so is one the service took without moving on. A
# Retry-After past the retry deadline gives up.
func sendSession(
    c as Client,
    session as UploadSession,
    src as string,
    size as int,
    fragment as int) {
    def s as UploadSession init $session;
    def failures as int init 0;
    def attempts as int init setting($c.options.maxAttempts, MAX_ATTEMPTS);
    def f as fs.File init fs.open($src, "read");
    defer fs.close($f);
    def what as string init "PUT upload session";
    def done as json.Value init json.decode("null");
    while (json.typeOf($done) == "null") {
        def range as list of int init nextRange($s, $size, $fragment);
        fs.seek($f, $range[0]);
        def data as bytes init fs.readBytes($f, $range[1] - $range[0]);
        if (len($data) != $range[1] - $range[0]) {
            fail("upload session: " + shown($src) + " changed size while it was sent");
        }
        def headers as map of string to string init {
            "Content-Range": "bytes " + convert.toString($range[0]) + "-" +
                convert.toString($range[1] - 1) + "/" + convert.toString($size)
        };
        def r as Reply init Reply{status: 0, headers: {}, body: ""};
        try {
            $r = once(
                $c,
                "PUT",
                $s.uploadUrl,
                $headers,
                Body{data: $data},
                setting($c.options.replyLimit, REPLY_LIMIT),
                $what);
        } catch (e) {
            if ($e.kind == "cancelled" or $e.kind == "limit" or $e.kind == ERROR_KIND) {
                throw $e;
            }
            $failures = $failures + 1;
            if ($failures >= $attempts) {
                throw $e;
            }
        }
        if ($r.status == 200 or $r.status == 201) {
            $done = expectMap(decoded($r.body, $what), $what);
        } elseif ($r.status == 202) {
            $s = sessionFrom(decoded($r.body, $what), $what, $s.uploadUrl);
            if (nextRange($s, $size, $fragment)[0] > $range[0]) {
                $failures = 0;
            } else {
                $failures = $failures + 1;
                if ($failures >= $attempts) {
                    fail($what + ": the service keeps asking for the range " +
                        shown($s.nextRanges[0]));
                }
            }
        } else {
            if ($r.status != 0) {
                $failures = $failures + 1;
                if (not fragmentRetryable($r.status) or $failures >= $attempts) {
                    refused($what, $r);
                }
            }
            def wait as int init backoffMs($c, $failures);
            if (hasRetryAfter($r.headers)) {
                $wait = retryAfterMs($r.headers);
                if ($wait > setting($c.options.retryDeadlineMs, RETRY_DEADLINE_MS)) {
                    refused($what, $r);
                }
            }
            sleepMs($wait);
            $s = sessionStatus($c, $s);
        }
    }
    return itemFrom($done, $what);
}

# sourceSize is the size of a regular file to upload.
func sourceSize(src as string) {
    if (not fs.isFile($src)) {
        fail("not a regular file: " + shown($src));
    }
    return fs.stat($src).size;
}

/**
 * Send the rest of a file to an upload session, from the ranges the service
 * says it still expects. The session is left open when this fails, for
 * another `resume` or `cancelSession`.
 *
 * @param c {Client} the client
 * @param session {UploadSession} the session from `createSession`
 * @param src {string} the local file, unchanged since the session began
 * @param options {UploadOptions} the fragment size
 * @return {Item} the uploaded file
 * @throws {OneDriveError} kind "onedrive" for a bad option, a file that changed size, an expired
 *   session, or a fragment refused past the attempts
 */
export func resume(
    c as Client,
    session as UploadSession,
    src as string,
    options as UploadOptions) as Item {
    def fragment as int init fragmentOf($options);
    def size as int init sourceSize($src);
    return sendSession($c, sessionStatus($c, $session), $src, $size, $fragment);
}

/**
 * Upload a local file: a single PUT up to `SIMPLE_UPLOAD_LIMIT`, an upload
 * session in `DEFAULT_FRAGMENT` fragments above. The folder must exist; a
 * taken name is refused.
 *
 * @param c {Client} the client
 * @param src {string} the local file
 * @param dest {string} the file's path in the drive
 * @return {Item} the uploaded file
 * @throws {OneDriveError} kind "onedrive" for a bad path, a missing file or a refused request
 */
export func upload(c as Client, src as string, dest as string) as Item {
    def o as UploadOptions;
    return uploadWith($c, $src, $dest, $o);
}

/**
 * `upload` with a conflict behaviour, a fragment size, or an upload session
 * for any size. A session that fails is cancelled.
 *
 * @param c {Client} the client
 * @param src {string} the local file
 * @param dest {string} the file's path in the drive
 * @param options {UploadOptions} the settings
 * @return {Item} the uploaded file
 * @throws {OneDriveError} kind "onedrive" for a bad path or option, a missing file, an empty file
 *   with `useSession`, or a refused request
 */
export func uploadWith(
    c as Client,
    src as string,
    dest as string,
    options as UploadOptions) as Item {
    def fragment as int init fragmentOf($options);
    checkConflict($options.conflict);
    uploadTarget($dest);
    def size as int init sourceSize($src);
    if (not $options.useSession and $size <= SIMPLE_UPLOAD_LIMIT) {
        return simpleUpload($c, $dest, Body{data: fs.readBytes($src)}, $options.conflict);
    }
    if ($size == 0) {
        fail("an upload session cannot send an empty file");
    }
    def s as UploadSession init createSession($c, $dest, $options);
    def out as Item;
    try {
        $out = sendSession($c, $s, $src, $size, $fragment);
    } catch (e) {
        try {
            cancelSession($c, $s);
        } catch (ignored) {
            # the session expires on its own; the first error is the one to report
            $s.nextRanges = [];
        }
        throw $e;
    }
    return $out;
}

# --- delta --------------------------------------------------------------------------------

# deltaRound follows a delta's pages from `start` to its delta link. A 410
# (the old link is no good) starts over once, from the Location the service
# names or from the drive's first delta.
func deltaRound(c as Client, start as string) {
    def url as string init $start;
    def items as list of Item init [];
    def pages as int init 0;
    def reset as bool init false;
    def deltaLink as string init "";
    while ($deltaLink == "") {
        def what as string init said("GET", routeOf($c, $url));
        $pages = $pages + 1;
        if ($pages > pageCap($c)) {
            tooManyPages($what, pageCap($c));
        }
        def r as Reply init send(
            $c,
            "GET",
            $url,
            {"Accept": "application/json"},
            noBody(),
            true,
            $what);
        if ($r.status == 410 and not $reset) {
            $reset = true;
            $items = [];
            $url = apiUrl($c, driveRoute($c) + "/root/delta");
            def loc as string init headerOf($r.headers, "location");
            if ($loc != "") {
                $url = sameApi($c, $loc, "delta restart link");
            }
            continue;
        }
        if ($r.status < 200 or $r.status > 299) {
            refused($what, $r);
        }
        def p as Page init pageFrom($c, decoded($r.body, $what), $what);
        for (def it in $p.items) {
            $items[] = $it;
        }
        if ($p.deltaLink == "" and $p.nextLink == "") {
            fail($what + ": a delta page has neither a next link nor a delta link");
        }
        $deltaLink = $p.deltaLink;
        $url = $p.nextLink;
    }
    return Delta{items: $items, deltaLink: $deltaLink, reset: $reset};
}

/**
 * The changes in the drive since a delta link, every page (at most
 * `Options.maxPages`). `""` starts from scratch: every item, and a link for
 * the next round. When the service refuses an old link (410, a resync), the
 * round starts over and `reset` is true.
 *
 * @param c {Client} the client
 * @param deltaLink {string} the link from the last round; "" for the first
 * @return {Delta} the items and the next link
 * @throws {Error} kind "limit" past the page cap
 * @throws {OneDriveError} kind "onedrive" for a link off the Graph URL, a refused request or a
 *   malformed page
 */
export func delta(c as Client, deltaLink as string) as Delta {
    if ($deltaLink == "") {
        return deltaRound($c, apiUrl($c, driveRoute($c) + "/root/delta"));
    }
    return deltaRound($c, sameApi($c, $deltaLink, "delta link"));
}

/**
 * A delta link for the drive as it is now, without listing it: the next
 * `delta` returns only later changes.
 *
 * @param c {Client} the client
 * @return {string} the delta link
 * @throws {OneDriveError} kind "onedrive" for a refused request or a malformed reply
 */
export func deltaLatest(c as Client) as string {
    def d as Delta init deltaRound($c, apiUrl($c, driveRoute($c) + "/root/delta?token=latest"));
    return $d.deltaLink;
}

# --- sharing -------------------------------------------------------------------------------

# permissionFrom builds a Permission.
func permissionFrom(v as json.Value, what as string) {
    if (json.typeOf($v) != "map") {
        fail($what + ": a permission is not a JSON object");
    }
    def roles as list of string init [];
    def t as string init json.typeOf($v, "/roles");
    if ($t == "list") {
        for (def k in 0..json.length($v, "/roles")) {
            $roles[] = required($v, "/roles/" + convert.toString($k), $what);
        }
    } elseif ($t != "missing" and $t != "null") {
        fail($what + ": /roles is not a list");
    }
    def grantee as string init "";
    for (def ptr in [
        "/grantedToV2/user/email",
        "/grantedToV2/user/displayName",
        "/grantedTo/user/email",
        "/grantedTo/user/displayName",
        "/invitation/email"
    ]) {
        if ($grantee == "") {
            $grantee = text($v, $ptr, $what);
        }
    }
    return Permission{
        id: required($v, "/id", $what),
        roles: $roles,
        linkType: text($v, "/link/type", $what),
        linkScope: text($v, "/link/scope", $what),
        linkUrl: text($v, "/link/webUrl", $what),
        expiration: text($v, "/expirationDateTime", $what),
        grantedTo: $grantee,
        hasPassword: flag($v, "/hasPassword", $what)
    };
}

# permissionsFrom reads the `value` list of permissions.
func permissionsFrom(v as json.Value, what as string) {
    expectMap($v, $what);
    if (json.typeOf($v, "/value") != "list") {
        fail($what + ": the reply has no value list");
    }
    def out as list of Permission init [];
    for (def k in 0..json.length($v, "/value")) {
        $out[] = permissionFrom(json.get($v, "/value/" + convert.toString($k)), $what);
    }
    return $out;
}

/**
 * Create a sharing link to an item, the tenant's default scope, no expiry.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id
 * @param type {string} `view`, `edit` or `embed`
 * @return {Permission} the link
 * @throws {OneDriveError} kind "onedrive" for a bad type or a refused request
 */
export func createLink(c as Client, ref as string, type as string) as Permission {
    def o as LinkOptions;
    return createLinkWith($c, $ref, $type, $o);
}

/**
 * `createLink` with a scope, an expiry or a password.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id
 * @param type {string} `view`, `edit` or `embed`
 * @param options {LinkOptions} the settings
 * @return {Permission} the link (an existing equal link is returned as it is)
 * @throws {OneDriveError} kind "onedrive" for a bad type, scope, expiry or password, or a refused
 *   request
 */
export func createLinkWith(
    c as Client,
    ref as string,
    type as string,
    options as LinkOptions) as Permission {
    if (not lists.contains(["view", "edit", "embed"], $type)) {
        fail("a link type is view, edit or embed, got " + shown($type));
    }
    def route as string init itemRoute($c, $ref, "/createLink");
    def body as json.Value init json.map();
    $body = json.set($body, "/type", $type);
    if ($options.scope != "") {
        if (not lists.contains(["anonymous", "organization", "users"], $options.scope)) {
            fail("a link scope is anonymous, organization or users, got " + shown($options.scope));
        }
        $body = json.set($body, "/scope", $options.scope);
    }
    if ($options.expiration != "") {
        $body = json.set($body, "/expirationDateTime", checkTime($options.expiration));
    }
    if ($options.password != "") {
        if (regex.matches(CONTROL, $options.password)) {
            fail("a link password holds no control character");
        }
        $body = json.set($body, "/password", $options.password);
    }
    return permissionFrom(api($c, "POST", $route, jsonBody($body)), said("POST", $route));
}

/**
 * The sharing links and grants of an item.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id
 * @return {list of Permission} the permissions
 * @throws {OneDriveError} kind "onedrive" for a refused request or a malformed reply
 * @throws {Error} kind "limit" past the page cap
 */
export func permissions(c as Client, ref as string) as list of Permission {
    def route as string init itemRoute($c, $ref, "/permissions");
    def out as list of Permission init [];
    for (def node in valuesOf($c, $route)) {
        $out[] = permissionFrom($node, said("GET", $route));
    }
    return $out;
}

/**
 * Remove a sharing link or grant.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id
 * @param id {string} the permission id
 * @throws {OneDriveError} kind "onedrive" for a bad id or a refused request (an inherited
 *   permission cannot be removed)
 */
export func deletePermission(c as Client, ref as string, id as string) as null {
    def route as string init itemRoute($c, $ref, "/permissions/" + checkId($id, "permission id"));
    exchange($c, "DELETE", apiUrl($c, $route), noBody(), said("DELETE", $route));
    return;
}

/**
 * Share an item with people by e-mail: they must sign in, and get an
 * e-mail.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id
 * @param emails {list of string} the recipients' addresses
 * @param role {string} `read` or `write`
 * @return {list of Permission} the grants made
 * @throws {OneDriveError} kind "onedrive" for no or a bad address, a bad role or a refused request
 */
export func invite(
    c as Client,
    ref as string,
    emails as list of string,
    role as string) as list of Permission {
    def o as InviteOptions;
    return inviteWith($c, $ref, $emails, $role, $o);
}

/**
 * `invite` with a message, an expiry, no sign-in or no e-mail.
 *
 * @param c {Client} the client
 * @param ref {string} a path or an item id
 * @param emails {list of string} the recipients' addresses
 * @param role {string} `read` or `write`
 * @param options {InviteOptions} the settings
 * @return {list of Permission} the grants made
 * @throws {OneDriveError} kind "onedrive" for no or a bad address, a bad role or option, or a
 *   refused request
 */
export func inviteWith(
    c as Client,
    ref as string,
    emails as list of string,
    role as string,
    options as InviteOptions) as list of Permission {
    if (not lists.contains(["read", "write"], $role)) {
        fail("an invitation role is read or write, got " + shown($role));
    }
    if (len($emails) == 0) {
        fail("an invitation needs at least one address");
    }
    if ($options.noSignIn and $options.noNotification) {
        fail("an invitation asks to sign in or sends an e-mail: not both noSignIn and " +
            "noNotification");
    }
    def recipients as list of json.Value init [];
    for (def e in $emails) {
        if (len($e) > 320 or not regex.matches(EMAIL_PATTERN, $e)) {
            fail("not an e-mail address: " + shown($e));
        }
        $recipients[] = json.map({"email": $e});
    }
    def route as string init itemRoute($c, $ref, "/invite");
    def body as json.Value init json.map();
    $body = json.set($body, "/recipients", json.list($recipients));
    $body = json.set($body, "/roles", json.list([$role]));
    $body = json.set($body, "/requireSignIn", not $options.noSignIn);
    $body = json.set($body, "/sendInvitation", not $options.noNotification);
    if ($options.message != "") {
        if (len($options.message) > 2000 or
            regex.matches('[\x00-\x09\x0b-\x1f\x7f-\x9f]', $options.message)) {
            fail("an invitation message is at most 2000 characters without control characters");
        }
        $body = json.set($body, "/message", $options.message);
    }
    if ($options.expiration != "") {
        $body = json.set($body, "/expirationDateTime", checkTime($options.expiration));
    }
    return permissionsFrom(api($c, "POST", $route, jsonBody($body)), said("POST", $route));
}

# --- versions ------------------------------------------------------------------------------

/**
 * The earlier versions of a file, as Graph lists them (newest first).
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @return {list of Version} the versions
 * @throws {OneDriveError} kind "onedrive" for a refused request or a malformed reply
 * @throws {Error} kind "limit" past the page cap
 */
export func versions(c as Client, ref as string) as list of Version {
    def route as string init itemRoute($c, $ref, "/versions");
    def what as string init said("GET", $route);
    def out as list of Version init [];
    for (def node in valuesOf($c, $route)) {
        if (json.typeOf($node) != "map") {
            fail($what + ": a version is not a JSON object");
        }
        def id as string init required($node, "/id", $what);
        checkId($id, "version id from the service");
        $out[] = Version{
            id: $id,
            size: number($node, "/size", $what),
            modified: text($node, "/lastModifiedDateTime", $what),
            modifiedBy: text($node, "/lastModifiedBy/user/displayName", $what)
        };
    }
    return $out;
}

/**
 * Download a version of a file, as `download` does.
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @param versionId {string} the version, from `versions`
 * @param dest {string} the local file to write; its folder must exist
 * @return {int} the bytes written
 * @throws {Error} kind "limit" for a version over `DOWNLOAD_LIMIT`
 * @throws {OneDriveError} kind "onedrive" for a bad reference, id or destination, or a refused
 *   request
 */
export func downloadVersion(
    c as Client,
    ref as string,
    versionId as string,
    dest as string) as int {
    def o as DownloadOptions;
    return downloadVersionWith($c, $ref, $versionId, $dest, $o);
}

/**
 * `downloadVersion` with its own size cap.
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @param versionId {string} the version, from `versions`
 * @param dest {string} the local file to write; its folder must exist
 * @param options {DownloadOptions} the cap
 * @return {int} the bytes written
 * @throws {Error} kind "limit" for a version over the cap
 * @throws {OneDriveError} kind "onedrive" for a bad reference, id, destination or option, or a
 *   refused request
 */
export func downloadVersionWith(
    c as Client,
    ref as string,
    versionId as string,
    dest as string,
    options as DownloadOptions) as int {
    def route as string init itemRoute(
        $c,
        $ref,
        "/versions/" + checkId($versionId, "version id") + "/content");
    return fetchTo($c, $route, $dest, $options);
}

/**
 * Make an earlier version the current one (the current one becomes a
 * version).
 *
 * @param c {Client} the client
 * @param ref {string} the file: a path or an item id
 * @param versionId {string} the version, from `versions`
 * @throws {OneDriveError} kind "onedrive" for a bad id or a refused request
 */
export func restoreVersion(c as Client, ref as string, versionId as string) as null {
    def route as string init itemRoute(
        $c,
        $ref,
        "/versions/" + checkId($versionId, "version id") + "/restoreVersion");
    exchange($c, "POST", apiUrl($c, $route), noBody(), said("POST", $route));
    return;
}
