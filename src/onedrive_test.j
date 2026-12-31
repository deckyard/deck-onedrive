# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
# pragma-jennifer-version: >=0.29.0

/**
 * White-box tests for onedrive: jennifer test src/onedrive_test.j
 *
 * The checks and parsers are tested directly. Requests go to `httpd` servers
 * on loopback ports, in spawned tasks: a fake Graph that answers canned
 * replies in order (also the token endpoint, under the same base), and a
 * fake download or upload host. Each hands back what it received. Nothing
 * leaves the machine.
 */
use httpd;
use os;
use task;
use testing;

/** A canned reply. */
def struct Canned {
    status as int,
    headers as map of string to string,
    body as string
};

/** One request as a fake server saw it. */
def struct Seen {
    method as string,
    path as string,
    query as string,
    auth as string,
    range as string,
    contentType as string,
    body as bytes
};

/** A running fake server. */
def struct Fake {
    srv as httpd.Server,
    url as string,
    t as task of list of Seen
};

/**
 * Answer one request per reply, in order. With `noAuth`, a request that
 * carries an Authorization header is answered 401 instead: the fake download
 * host asserts it never sees the token.
 *
 * @param srv {httpd.Server} the listening server
 * @param replies {list of Canned} the replies
 * @param noAuth {bool} refuse a request with an Authorization header
 * @return {list of Seen} the requests
 */
func serve(srv as httpd.Server, replies as list of Canned, noAuth as bool) {
    def seen as list of Seen init [];
    for (def r in $replies) {
        def req as httpd.Request init httpd.accept($srv);
        def s as Seen init Seen{
            method: httpd.method($req),
            path: httpd.path($req),
            query: httpd.rawQuery($req),
            auth: httpd.header($req, "Authorization"),
            range: httpd.header($req, "Content-Range"),
            contentType: httpd.header($req, "Content-Type"),
            body: httpd.body($req)
        };
        $seen[] = $s;
        if ($noAuth and $s.auth != "") {
            httpd.respond($req, 401, "the token reached the download host");
            continue;
        }
        for (def name in $r.headers) {
            httpd.setHeader($req, $name, $r.headers[$name]);
        }
        httpd.respond($req, $r.status, $r.body);
    }
    return $seen;
}

/**
 * Start a fake server.
 *
 * @param replies {list of Canned} the replies
 * @param noAuth {bool} refuse a request with an Authorization header
 * @return {Fake} the server
 */
func startFake(replies as list of Canned, noAuth as bool) {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def t as task of list of Seen init spawn {
        return serve($srv, $replies, $noAuth);
    };
    return Fake{srv: $srv, url: "http://" + httpd.address($srv), t: $t};
}

/**
 * A fake Graph (and token endpoint).
 *
 * @param replies {list of Canned} the replies
 * @return {Fake} the server
 */
func fake(replies as list of Canned) {
    return startFake($replies, false);
}

/**
 * A fake pre-authenticated host: refuses any request carrying a token.
 *
 * @param replies {list of Canned} the replies
 * @return {Fake} the server
 */
func host(replies as list of Canned) {
    return startFake($replies, true);
}

# How long `finish` waits for the fake to be asked for every reply. A client
# that stops early would otherwise leave the test waiting on a request that
# never comes.
def const FAKE_WAIT_MS as int init 10000;

/**
 * Stop a fake server, failing the test when the client has not asked for
 * every reply within `FAKE_WAIT_MS`.
 *
 * @param f {Fake} the server
 * @return {list of Seen} what it received
 */
func finish(f as Fake) {
    try {
        def seen as list of Seen init task.waitTimeout($f.t, FAKE_WAIT_MS);
        httpd.shutdown($f.srv);
        return $seen;
    } catch (e) {
        if ($e.kind != "timeout") {
            throw $e;
        }
        httpd.shutdown($f.srv);
        task.cancel($f.t);
        task.discard($f.t);
        throw Error{
            kind: "test",
            message: "the fake was not asked for every reply within " +
                convert.toString(FAKE_WAIT_MS) + " ms",
            file: "",
            line: 0,
            col: 0
        };
    }
}

/**
 * A JSON reply.
 *
 * @param status {int} the status
 * @param body {string} the JSON
 * @return {Canned} the reply
 */
func reply(status as int, body as string) {
    return Canned{status: $status, headers: {"Content-Type": "application/json"}, body: $body};
}

/**
 * A 200 JSON reply.
 *
 * @param body {string} the JSON
 * @return {Canned} the reply
 */
func ok(body as string) {
    return reply(200, $body);
}

/**
 * A reply with headers and no body.
 *
 * @param status {int} the status
 * @param headers {map of string to string} the headers
 * @return {Canned} the reply
 */
func bare(status as int, headers as map of string to string) {
    return Canned{status: $status, headers: $headers, body: ""};
}

/**
 * A Graph refusal.
 *
 * @param status {int} the status
 * @param code {string} Graph's error code
 * @return {Canned} the reply
 */
func refusal(status as int, code as string) {
    return reply(
        $status,
        '{"error":{"code":"' + $code + '","message":"refused here",' +
            '"innerError":{"request-id":"body-rid","date":"2026-12-07T00:00:00"}}}');
}

/**
 * A token reply from the identity platform.
 *
 * @param access {string} the access token
 * @param refresh {string} the refresh token
 * @return {Canned} the reply
 */
func tokenReply(access as string, refresh as string) {
    return ok('{"token_type":"Bearer","scope":"Files.ReadWrite","expires_in":3600,' +
        '"access_token":"' + $access + '","refresh_token":"' + $refresh + '"}');
}

/**
 * The OAuth2 settings pointing at a fake.
 *
 * @param f {Fake} the server
 * @return {oauth.Config} the settings
 */
func cfgOf(f as Fake) {
    return configAt($f.url, "common", "cid", "", SCOPE_FILES);
}

/**
 * A token.
 *
 * @param access {string} the access token
 * @param expiresAt {int} its expiry, Unix seconds
 * @return {oauth.Token} the token
 */
func tok(access as string, expiresAt as int) {
    return oauth.Token{
        accessToken: $access,
        tokenType: "Bearer",
        refreshToken: "rt-1",
        scope: "Files.ReadWrite",
        expiresAt: $expiresAt,
        idToken: "",
        extra: {}
    };
}

/**
 * Settings that make retries quick.
 *
 * @return {Options} the settings
 */
func quick() {
    def o as Options;
    $o.backoffMs = 1;
    return $o;
}

/**
 * A user client for a fake Graph with a valid token.
 *
 * @param f {Fake} the server
 * @return {Client} the client
 */
func authed(f as Fake) {
    def later as int init time.unix(time.now()) + 3600;
    return withOptions(
        withGraphUrl(client(cfgOf($f), tok("at-1", $later)), $f.url + "/v1.0"),
        quick());
}

/**
 * A request body as text.
 *
 * @param s {Seen} the request
 * @return {string} the body
 */
func textOf(s as Seen) {
    return encoding.decode("utf-8", $s.body);
}

/**
 * The deck's error, its kind checked.
 *
 * @param e {OneDriveError} the error
 * @return {OneDriveError} the error
 */
func odOf(e as OneDriveError) {
    testing.assertEqual($e.kind, ERROR_KIND);
    return $e;
}

/**
 * The message of a caught generic error, its kind checked.
 *
 * @param e {Error} the error
 * @param kind {string} the expected kind
 * @return {string} its message
 */
func kindOf(e as Error, kind as string) {
    testing.assertEqual($e.kind, $kind);
    return $e.message;
}

/**
 * Fail a test whose call was meant to throw.
 */
func missed() {
    throw Error{kind: "test", message: "the call did not fail"};
}

/**
 * A scratch directory.
 *
 * @return {string} its path
 */
func scratch() {
    return fs.makeTempDir(os.tempDir(), "onedrive-test-");
}

/**
 * A file of `n` bytes, byte k = k % 251.
 *
 * @param dir {string} the folder
 * @param n {int} the size
 * @return {string} its path
 */
func sample(dir as string, n as int) {
    def b as bytes;
    for (def k in 0..$n) {
        $b[] = $k % 251;
    }
    def p as string init $dir + "/sample.bin";
    fs.writeBytes($p, $b);
    return $p;
}

def const ITEM as string init '{"id":"A1","name":"a b.txt","size":5,"eTag":"e1","cTag":"c1",' +
    '"createdDateTime":"2026-01-01T00:00:00Z","lastModifiedDateTime":"2026-01-02T00:00:00Z",' +
    '"webUrl":"https://onedrive.live.com/a","parentReference":{"driveId":"D1","id":"P1",' +
    '"path":"/drive/root:/docs"},"file":{"mimeType":"text/plain",' +
    '"hashes":{"quickXorHash":"qx","sha1Hash":"s1"}}}';

def const FOLDER as string init '{"id":"F1","name":"docs","size":10,' +
    '"parentReference":{"driveId":"D1","id":"R1","path":"/drive/root:"},"folder":{"childCount":2}}';

# --- checks ---------------------------------------------------------------------

func testNames() {
    for (def good in ["a.txt", "Report (1).pdf", "x", "con.txt", "#tag", "100%"]) {
        testing.assertTrue(isValidName($good));
    }
    for (def bad in [
        "",
        ".",
        "..",
        "a:b",
        "a*b",
        "a?b",
        "a\"b",
        "a<b",
        "a>b",
        "a|b",
        "a/b",
        'a\b',
        " a",
        "a ",
        "a\tb",
        "CON",
        "lpt9",
        "Desktop.ini",
        ".lock",
        "~$doc.docx",
        "x_vti_y",
        strings.replicate("n", 256)
    ]) {
        testing.assertFalse(isValidName($bad));
    }
    testing.assertTrue(isValidName(strings.replicate("n", 255)));
}

func testPathsAndIdsAreChecked() {
    testing.assertEqual(checkPath("/"), "/");
    testing.assertEqual(checkPath("/a b/c.txt"), "/a b/c.txt");
    for (def bad in [
        "",
        "a",
        "/a/",
        "//a",
        "/a/../b",
        "/a:b",
        "/" + strings.replicate("a/", 200) + "b"
    ]) {
        try {
            checkPath($bad);
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "path");
        }
    }
    testing.assertEqual(
        checkRef("01BYE5RZ6QN3ZWBTUFOFD3GSPGOHDJD36K"),
        "01BYE5RZ6QN3ZWBTUFOFD3GSPGOHDJD36K");
    testing.assertEqual(checkRef("D4648F06C91D9D3D!54927"), "D4648F06C91D9D3D!54927");
    for (def bad in ["a b", "a?b", "a#b", "a:b", "a%2F", "a\nb", ""]) {
        try {
            checkRef($bad);
            missed();
        } catch (e) {
            testing.assertEqual(odOf($e).status, 0);
        }
    }
}

func testItemRoutes() {
    def c as Client init client(config("common", "cid", ""), tok("at", 0));
    testing.assertEqual(itemRoute($c, "/", ""), "/me/drive/root");
    testing.assertEqual(itemRoute($c, "/", "/children"), "/me/drive/root/children");
    testing.assertEqual(
        itemRoute($c, "/a b/ü#%.txt", ""),
        "/me/drive/root:/a%20b/%C3%BC%23%25.txt");
    testing.assertEqual(itemRoute($c, "/a/b", "/children"), "/me/drive/root:/a/b:/children");
    testing.assertEqual(itemRoute($c, "X!1", "/content"), "/me/drive/items/X!1/content");
    testing.assertEqual(itemRoute(withDrive($c, "b!xyz-1"), "/", ""), "/drives/b!xyz-1/root");
    testing.assertEqual(
        itemRoute(withUserDrive($c, "ada@contoso.com"), "/a", ""),
        "/users/ada@contoso.com/drive/root:/a");
    testing.assertEqual(
        itemRoute(withSiteDrive($c, "contoso.sharepoint.com,1-2,3-4"), "/", ""),
        "/sites/contoso.sharepoint.com,1-2,3-4/drive/root");
    testing.assertEqual(itemRoute(withMyDrive(withDrive($c, "d")), "/", ""), "/me/drive/root");
    try {
        withDrive($c, "a/b");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "drive id");
    }
}

func testConfig() {
    def cfg as oauth.Config init config("consumers", "cid", "");
    testing.assertEqual(
        $cfg.tokenUrl,
        "https://login.microsoftonline.com/consumers/oauth2/v2.0/token");
    testing.assertEqual(
        $cfg.deviceUrl,
        "https://login.microsoftonline.com/consumers/oauth2/v2.0/devicecode");
    testing.assertEqual($cfg.scope, SCOPE_FILES);
    testing.assertEqual($cfg.clientSecret, "");
    def app as oauth.Config init appConfig("contoso.onmicrosoft.com", "cid", "secret");
    testing.assertEqual($app.scope, SCOPE_APP);
    testing.assertEqual($app.clientSecret, "secret");
    testing.assertEqual(
        $app.tokenUrl,
        "https://login.microsoftonline.com/contoso.onmicrosoft.com/oauth2/v2.0/token");
    for (def t in ["common", "Organizations", "consumers"]) {
        try {
            appConfig($t, "cid", "secret");
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "tenant id or domain");
        }
    }
    for (def t in ["", "a/b", "-x", "a b"]) {
        try {
            config($t, "cid", "");
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "tenant");
        }
    }
    for (def u in [
        "http://login.example.com",
        "https://login.example.com/",
        "ftp://x",
        "https://a@b"
    ]) {
        try {
            configAt($u, "common", "cid", "", "");
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "login URL");
        }
    }
    try {
        appConfig("contoso.com", "cid", "");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "client secret");
    }
}

func testCleartextIsRefused() {
    def c as Client init client(config("common", "cid", ""), tok("at", 0));
    for (def u in ["http://graph.example.com/v1.0", "https://x/v1.0?a=1", "graph.microsoft.com"]) {
        try {
            withGraphUrl($c, $u);
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "Graph URL");
        }
    }
    testing.assertEqual(
        withGraphUrl($c, "http://127.0.0.1:9/v1.0/").graphUrl,
        "http://127.0.0.1:9/v1.0");
    # an exported field set by hand is caught when a request is made, before
    # anything is sent
    $c.graphUrl = "http://graph.example.com/v1.0";
    try {
        item($c, "/a");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not https");
    }
}

func testOptionsAreChecked() {
    def c as Client init client(config("common", "cid", ""), tok("at", 0));
    def o as Options;
    $o.maxPages = -1;
    try {
        withOptions($c, $o);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "Options.maxPages");
    }
    try {
        client(config("common", "cid", ""), tok("", 0));
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "no access token");
    }
    def bad as oauth.Token init tok("at", 0);
    $bad.tokenType = "MAC";
    try {
        client(config("common", "cid", ""), $bad);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not a bearer token");
    }
}

func testFragmentsAndRanges() {
    def o as UploadOptions;
    testing.assertEqual(fragmentOf($o), DEFAULT_FRAGMENT);
    $o.fragmentBytes = FRAGMENT_UNIT * 3;
    testing.assertEqual(fragmentOf($o), 983040);
    for (def bad in [1000, MAX_FRAGMENT + FRAGMENT_UNIT, -FRAGMENT_UNIT]) {
        $o.fragmentBytes = $bad;
        try {
            fragmentOf($o);
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "fragmentBytes");
        }
    }
    def s as UploadSession init UploadSession{
        uploadUrl: "https://x",
        expiration: "",
        nextRanges: ["0-"]
    };
    testing.assertEqual(nextRange($s, 1000, 327680), [0, 1000]);
    testing.assertEqual(nextRange($s, 700000, 327680), [0, 327680]);
    $s.nextRanges = ["327680-", "900000-"];
    testing.assertEqual(nextRange($s, 700000, 327680), [327680, 655360]);
    $s.nextRanges = ["10-19"];
    testing.assertEqual(nextRange($s, 700000, 327680), [10, 20]);
    for (def bad in [["700000-"], ["5-800000"], []]) {
        $s.nextRanges = $bad;
        try {
            nextRange($s, 700000, 327680);
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "upload session");
        }
    }
}

func testItemParsing() {
    def it as Item init itemFrom(json.decode(ITEM), "t");
    testing.assertEqual($it.id, "A1");
    testing.assertEqual($it.path, "/docs/a b.txt");
    testing.assertEqual($it.size, 5);
    testing.assertFalse($it.isFolder);
    testing.assertEqual($it.mimeType, "text/plain");
    testing.assertEqual($it.quickXorHash, "qx");
    testing.assertEqual($it.sha1Hash, "s1");
    testing.assertEqual($it.driveId, "D1");
    testing.assertEqual($it.parentId, "P1");
    testing.assertEqual($it.modified, "2026-01-02T00:00:00Z");
    def f as Item init itemFrom(json.decode(FOLDER), "t");
    testing.assertTrue($f.isFolder);
    testing.assertEqual($f.childCount, 2);
    testing.assertEqual($f.path, "/docs");
    def root as Item init itemFrom(
        json.decode('{"id":"R1","name":"root","root":{},"folder":{}}'),
        "t");
    testing.assertEqual($root.path, "/");
    def gone as Item init itemFrom(json.decode('{"id":"G1","deleted":{"state":"deleted"}}'), "t");
    testing.assertTrue($gone.deleted);
    testing.assertEqual($gone.name, "");
    for (def bad in [
        '[]',
        '{"name":"x"}',
        '{"id":"A1"}',
        '{"id":"A 1","name":"x"}',
        '{"id":"A1","name":"x","size":"5"}',
        '{"id":"A1","name":"x","size":-1}',
        '{"id":"A1","name":"x","folder":[]}',
        '{"id":"A1","name":"x","folder":{},"file":{}}',
        '{"id":"A1","name":7}'
    ]) {
        try {
            itemFrom(json.decode($bad), "GET /x");
            missed();
        } catch (e) {
            testing.assertEqual(odOf($e).status, 0);
        }
    }
}

# --- authentication ---------------------------------------------------------------

func testDeviceCodeFlow() {
    def f as Fake init fake([
        ok('{"device_code":"dc-1","user_code":"ABCD-EFGH",' +
            '"verification_uri":"https://microsoft.com/devicelogin","interval":1,' +
            '"expires_in":900}'),
        reply(400, '{"error":"authorization_pending","error_description":"waiting"}'),
        tokenReply("at-1", "rt-1")
    ]);
    def cfg as oauth.Config init cfgOf($f);
    def auth as oauth.DeviceAuth init oauth.deviceStart($cfg);
    testing.assertEqual($auth.userCode, "ABCD-EFGH");
    def c as Client init client($cfg, oauth.deviceWait($cfg, $auth));
    def seen as list of Seen init finish($f);
    testing.assertEqual($seen[0].path, "/common/oauth2/v2.0/devicecode");
    testing.assertContains(textOf($seen[0]), "client_id=cid");
    testing.assertContains(textOf($seen[0]), "scope=Files.ReadWrite+offline_access");
    testing.assertEqual($seen[1].path, "/common/oauth2/v2.0/token");
    testing.assertContains(textOf($seen[1]), "device_code=dc-1");
    testing.assertEqual(token($c).accessToken, "at-1");
    testing.assertEqual(token($c).refreshToken, "rt-1");
    testing.assertEqual($c.drive, "/me/drive");
}

func testRefreshWhenExpired() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([tokenReply("at-2", "rt-2"), ok(ITEM)]);
    def c as Client init withGraphUrl(client(cfgOf($f), tok("at-1", 1)), $f.url + "/v1.0");
    $c = withTokenFile($c, $dir + "/token.json");
    def copyOfC as Client init $c;
    def it as Item init item($c, "/docs/a b.txt");
    def seen as list of Seen init finish($f);
    testing.assertEqual($it.id, "A1");
    testing.assertEqual($seen[0].method, "POST");
    testing.assertContains(textOf($seen[0]), "grant_type=refresh_token");
    testing.assertContains(textOf($seen[0]), "refresh_token=rt-1");
    testing.assertEqual($seen[1].auth, "Bearer at-2");
    testing.assertEqual($seen[1].path, "/v1.0/me/drive/root:/docs/a b.txt");
    # the refreshed token is saved, and every copy of the client sees it
    testing.assertEqual(oauth.load($dir + "/token.json").accessToken, "at-2");
    testing.assertEqual(token($copyOfC).accessToken, "at-2");
    def again as Client init fromTokenFile(cfgOf($f), $dir + "/token.json");
    testing.assertEqual(token($again).refreshToken, "rt-2");
    testing.assertEqual($again.tokenFile, $dir + "/token.json");
}

func testRenewAfter401() {
    def f as Fake init fake([
        refusal(401, "InvalidAuthenticationToken"),
        tokenReply("at-2", "rt-2"),
        ok(ITEM)
    ]);
    def it as Item init item(authed($f), "A1");
    def seen as list of Seen init finish($f);
    testing.assertEqual($it.name, "a b.txt");
    testing.assertEqual($seen[0].auth, "Bearer at-1");
    testing.assertEqual($seen[1].path, "/common/oauth2/v2.0/token");
    testing.assertEqual($seen[2].auth, "Bearer at-2");
    testing.assertEqual($seen[2].path, "/v1.0/me/drive/items/A1");
}

func testExpiredWithoutRefreshToken() {
    def t as oauth.Token init tok("at-1", 1);
    $t.refreshToken = "";
    def c as Client init withGraphUrl(
        client(config("common", "cid", ""), $t),
        "http://127.0.0.1:1/v1.0");
    try {
        item($c, "/a");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "sign in again");
    }
}

func testAppClient() {
    def f as Fake init fake([tokenReply("app-1", ""), ok(FOLDER)]);
    def cfg as oauth.Config init configAt($f.url, "contoso.com", "cid", "secret", SCOPE_APP);
    def c as Client init withGraphUrl(appClient($cfg), $f.url + "/v1.0");
    try {
        item($c, "/");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "no /me drive");
    }
    try {
        withMyDrive($c);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "no /me drive");
    }
    def it as Item init item(withSiteDrive($c, "contoso.sharepoint.com,1,2"), "/docs");
    def seen as list of Seen init finish($f);
    testing.assertTrue($it.isFolder);
    testing.assertContains(textOf($seen[0]), "grant_type=client_credentials");
    testing.assertContains(textOf($seen[0]), "client_secret=secret");
    testing.assertEqual($seen[1].path, "/v1.0/sites/contoso.sharepoint.com,1,2/drive/root:/docs");
    testing.assertEqual($seen[1].auth, "Bearer app-1");
}

# --- items ---------------------------------------------------------------------------

func testDrive() {
    def f as Fake init fake([
        ok('{"id":"D1","driveType":"personal","owner":{"user":{"displayName":"Ada"}},' +
            '"quota":{"total":1000,"used":10,"remaining":990,"state":"normal","deleted":0}}')
    ]);
    def d as Drive init drive(authed($f));
    def seen as list of Seen init finish($f);
    testing.assertEqual($seen[0].path, "/v1.0/me/drive");
    testing.assertEqual($d.id, "D1");
    testing.assertEqual($d.owner, "Ada");
    testing.assertEqual($d.quotaRemaining, 990);
    testing.assertEqual($d.quotaState, "normal");
}

func testChildrenFollowsPages() {
    # the next link must point at the fake itself, so the replies are built
    # once its address is known
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def base as string init "http://" + httpd.address($srv);
    def next as string init $base + '/v1.0/me/drive/items/F1/children?$skiptoken=abc';
    def replies as list of Canned init [
        ok('{"value":[' + ITEM + '],"@odata.nextLink":"' + $next + '"}'),
        ok('{"value":[' + FOLDER + ']}')
    ];
    def t as task of list of Seen init spawn {
        return serve($srv, $replies, false);
    };
    def h as Fake init Fake{srv: $srv, url: $base, t: $t};
    def items as list of Item init children(authed($h), "/docs");
    def seen as list of Seen init finish($h);
    testing.assertEqual(len($items), 2);
    testing.assertEqual($items[0].id, "A1");
    testing.assertEqual($items[1].id, "F1");
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root:/docs:/children");
    testing.assertEqual($seen[1].path, "/v1.0/me/drive/items/F1/children");
    testing.assertEqual($seen[1].query, '$skiptoken=abc');
    testing.assertEqual($seen[1].auth, "Bearer at-1");
}

func testForeignNextLinkIsRefused() {
    def f as Fake init fake([
        ok('{"value":[],"@odata.nextLink":"https://evil.example/v1.0/me/drive/root/children"}')
    ]);
    try {
        children(authed($f), "/");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not under the Graph URL");
    }
    finish($f);
}

func testPageCap() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def base as string init "http://" + httpd.address($srv);
    def page as string init '{"value":[],"@odata.nextLink":"' + $base +
        '/v1.0/me/drive/root/children?p=2"}';
    def replies as list of Canned init [ok($page), ok($page)];
    def t as task of list of Seen init spawn {
        return serve($srv, $replies, false);
    };
    def h as Fake init Fake{srv: $srv, url: $base, t: $t};
    def o as Options;
    $o.maxPages = 2;
    try {
        children(withOptions(authed($h), $o), "/");
        missed();
    } catch (e) {
        testing.assertContains(kindOf($e, "limit"), "more than 2 pages");
    }
    testing.assertEqual(len(finish($h)), 2);
}

func testReplyCap() {
    def f as Fake init fake([ok(ITEM)]);
    def o as Options;
    $o.replyLimit = 100;
    try {
        item(withOptions(authed($f), $o), "A1");
        missed();
    } catch (e) {
        testing.assertContains(kindOf($e, "limit"), "onedrive: GET /me/drive/items/A1");
    }
    finish($f);
}

func testMalformedRepliesAreRefused() {
    def f as Fake init fake([
        ok('{"id":"A1","name":"x","size":"big"}'),
        ok('not json'),
        ok('{"value":{}}')
    ]);
    def c as Client init authed($f);
    for (def k in 0..2) {
        try {
            item($c, "A1");
            missed();
        } catch (e) {
            testing.assertEqual(odOf($e).status, 0);
        }
    }
    try {
        children($c, "/");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "no value list");
    }
    finish($f);
}

func testExistsAndMkdirAll() {
    def f as Fake init fake([
        refusal(404, "itemNotFound"),
        ok(ITEM),
        refusal(404, "notAllowed"),
        refusal(404, "itemNotFound"),
        refusal(404, "itemNotFound"),
        ok(FOLDER),
        reply(201, '{"id":"B1","name":"b","folder":{"childCount":0}}'),
        reply(201, '{"id":"C1","name":"c","folder":{"childCount":0}}')
    ]);
    def c as Client init authed($f);
    testing.assertFalse(exists($c, "/nope"));
    testing.assertTrue(exists($c, "A1"));
    try {
        exists($c, "/x");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 404);
        testing.assertEqual($e.code, "notAllowed");
    }
    def made as Item init mkdirAll($c, "/docs/b/c");
    def seen as list of Seen init finish($f);
    testing.assertEqual($made.id, "C1");
    testing.assertEqual($seen[3].path, "/v1.0/me/drive/root:/docs/b/c");
    testing.assertEqual($seen[4].path, "/v1.0/me/drive/root:/docs/b");
    testing.assertEqual($seen[5].path, "/v1.0/me/drive/root:/docs");
    testing.assertEqual($seen[6].method, "POST");
    testing.assertEqual($seen[6].path, "/v1.0/me/drive/items/F1/children");
    def body as json.Value init json.decode(textOf($seen[6]));
    testing.assertEqual(json.asString($body, "/name"), "b");
    testing.assertEqual(json.typeOf($body, "/folder"), "map");
    testing.assertEqual(json.asString($body, "/@microsoft.graph.conflictBehavior"), "fail");
    testing.assertEqual($seen[7].path, "/v1.0/me/drive/items/B1/children");
}

func testMkdirAllRefusesAFile() {
    def f as Fake init fake([ok(ITEM)]);
    try {
        mkdirAll(authed($f), "/docs/a b.txt");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "is a file");
    }
    finish($f);
}

func testMkdirRenameMoveRemove() {
    def f as Fake init fake([reply(201, FOLDER), ok(ITEM), ok(FOLDER), ok(ITEM), bare(204, {})]);
    def c as Client init authed($f);
    mkdir($c, "/", "docs");
    rename($c, "A1", "b.txt");
    move($c, "/docs/a b.txt", "/docs", "c.txt");
    remove($c, "/docs/c.txt");
    def seen as list of Seen init finish($f);
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root/children");
    testing.assertEqual($seen[1].method, "PATCH");
    testing.assertEqual(textOf($seen[1]), '{"name":"b.txt"}');
    testing.assertEqual($seen[2].path, "/v1.0/me/drive/root:/docs");
    testing.assertEqual($seen[3].path, "/v1.0/me/drive/root:/docs/a b.txt");
    testing.assertEqual(textOf($seen[3]), '{"parentReference":{"id":"F1"},"name":"c.txt"}');
    testing.assertEqual($seen[3].contentType, "application/json");
    testing.assertEqual($seen[4].method, "DELETE");
    for (def bad in ["", "a:b"]) {
        try {
            rename($c, "A1", $bad);
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "not a valid OneDrive name");
        }
    }
    try {
        remove($c, "/");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "root");
    }
}

func testSearchEncodesTheQuery() {
    def f as Fake init fake([ok('{"value":[' + ITEM + ']}')]);
    def hits as list of Item init search(authed($f), "it's a b");
    def seen as list of Seen init finish($f);
    testing.assertEqual(len($hits), 1);
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root/search(q='it''s a b')");
    try {
        search(authed($f), " ");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "search query");
    }
}

func testCall() {
    def f as Fake init fake([ok('{"value":[]}'), bare(204, {})]);
    def c as Client init authed($f);
    def v as json.Value init call($c, "get", "/me/drive/recent", "");
    testing.assertEqual(json.length($v, "/value"), 0);
    def none as json.Value init call($c, "POST", "/me/drive/items/A1/checkin", '{"comment":"x"}');
    testing.assertEqual(json.typeOf($none), "null");
    def seen as list of Seen init finish($f);
    testing.assertEqual($seen[0].method, "GET");
    testing.assertEqual(textOf($seen[1]), '{"comment":"x"}');
    for (def bad in ["me/drive", "/a b", "/a#b"]) {
        try {
            call($c, "GET", $bad, "");
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "route");
        }
    }
    try {
        call($c, "TRACE", "/me", "");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "method");
    }
}

# --- copy -------------------------------------------------------------------------------

func testCopyAndWait() {
    def mon as Fake init host([
        reply(202, '{"status":"inProgress","percentageComplete":50.0}'),
        ok('{"status":"completed","percentageComplete":100,"resourceId":"NEW1"}')
    ]);
    def f as Fake init fake([
        ok(FOLDER),
        Canned{status: 202, headers: {"Location": $mon.url + "/monitor/1?t=x"}, body: ""}
    ]);
    def c as Client init authed($f);
    def url as string init copy($c, "A1", "/docs", "copy.txt");
    testing.assertEqual($url, $mon.url + "/monitor/1?t=x");
    def w as WaitOptions;
    $w.intervalMs = 1;
    testing.assertEqual(waitCopyWith($c, $url, $w), "NEW1");
    def seen as list of Seen init finish($f);
    def polls as list of Seen init finish($mon);
    testing.assertEqual($seen[1].path, "/v1.0/me/drive/items/A1/copy");
    testing.assertEqual(
        textOf($seen[1]),
        '{"parentReference":{"driveId":"D1","id":"F1"},"name":"copy.txt"}');
    testing.assertEqual($polls[0].auth, "");
    testing.assertEqual($polls[1].auth, "");
    testing.assertEqual($polls[1].query, "t=x");
}

func testCopyStatusStates() {
    def mon as Fake init host([
        Canned{
            status: 303,
            headers: {"Location": "https://graph.example/v1.0/drives/D1/items/N9"},
            body: ""
        },
        ok('{"status":"failed","error":{"code":"nameAlreadyExists","message":"taken"}}'),
        ok('{"status":"exploded"}'),
        ok('{"status":"completed","resourceId":"N2"}')
    ]);
    def c as Client init authed($mon);
    def s as CopyStatus init copyStatus($c, $mon.url + "/m");
    testing.assertEqual($s.status, "completed");
    testing.assertEqual($s.resourceId, "N9");
    try {
        copyStatus($c, $mon.url + "/m");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).code, "nameAlreadyExists");
        testing.assertContains($e.message, "the copy failed");
    }
    try {
        copyStatus($c, $mon.url + "/m");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "unknown status");
    }
    testing.assertEqual(waitCopy($c, $mon.url + "/m"), "N2");
    finish($mon);
}

func testCopyDeadline() {
    def mon as Fake init host([reply(202, '{"status":"inProgress"}')]);
    def w as WaitOptions;
    $w.deadlineMs = 1;
    try {
        waitCopyWith(authed($mon), $mon.url + "/m", $w);
        missed();
    } catch (e) {
        testing.assertContains(kindOf($e, "timeout"), "did not complete");
    }
    finish($mon);
}

# --- downloads ---------------------------------------------------------------------------

func testDownloadFollowsTheRedirectWithoutTheToken() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def dl as Fake init host([Canned{status: 200, headers: {}, body: "hello"}]);
    def f as Fake init fake([bare(302, {"Location": $dl.url + "/dl/a?tempauth=x"})]);
    def n as int init download(authed($f), "/docs/a b.txt", $dir + "/a.txt");
    def seen as list of Seen init finish($f);
    def got as list of Seen init finish($dl);
    testing.assertEqual($n, 5);
    testing.assertEqual(fs.readString($dir + "/a.txt"), "hello");
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root:/docs/a b.txt:/content");
    testing.assertEqual($seen[0].auth, "Bearer at-1");
    testing.assertEqual($got[0].auth, "");
    testing.assertEqual($got[0].query, "tempauth=x");
    testing.assertEqual(fs.list($dir), ["a.txt"]);
}

func testDownloadCap() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def dl as Fake init host([Canned{status: 200, headers: {}, body: strings.replicate("x", 100)}]);
    def f as Fake init fake([bare(302, {"Location": $dl.url + "/dl"})]);
    def o as DownloadOptions;
    $o.maxBytes = 10;
    try {
        downloadWith(authed($f), "A1", $dir + "/a.txt", $o);
        missed();
    } catch (e) {
        testing.assertContains(kindOf($e, "limit"), "onedrive: GET download URL");
    }
    finish($f);
    finish($dl);
    # no partial file is left
    testing.assertEqual(fs.list($dir), []);
}

func testDownloadRefusals() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def nf as Canned init refusal(404, "itemNotFound");
    $nf.headers["request-id"] = "hdr-rid";
    def f as Fake init fake([$nf, bare(302, {"Location": "http://example.com/dl"})]);
    def c as Client init authed($f);
    try {
        download($c, "A1", $dir + "/a.txt");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 404);
        testing.assertEqual($e.code, "itemNotFound");
        testing.assertEqual($e.requestId, "hdr-rid");
        testing.assertEqual(
            $e.message,
            "onedrive: GET /me/drive/items/A1/content: HTTP 404: itemNotFound: refused here");
    }
    try {
        download($c, "A1", $dir + "/a.txt");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not https");
    }
    finish($f);
    for (def bad in ["", $dir, $dir + "/missing/a.txt"]) {
        try {
            download($c, "A1", $bad);
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "destination");
        }
    }
}

func testDownloadBytesFollowsTheRedirectWithoutTheToken() {
    def dl as Fake init host([Canned{status: 200, headers: {}, body: "hello bytes"}]);
    def f as Fake init fake([bare(302, {"Location": $dl.url + "/dl/a?tempauth=x"})]);
    def b as bytes init downloadBytes(authed($f), "/docs/a b.txt");
    def seen as list of Seen init finish($f);
    def got as list of Seen init finish($dl);
    testing.assertEqual(encoding.decode("utf-8", $b), "hello bytes");
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root:/docs/a b.txt:/content");
    testing.assertEqual($seen[0].auth, "Bearer at-1");
    testing.assertEqual($got[0].auth, "");
    testing.assertEqual($got[0].query, "tempauth=x");
}

func testDownloadBytesWithoutARedirectAndEmpty() {
    def f as Fake init fake([
        Canned{status: 200, headers: {}, body: strings.replicate("ab", 70000)},
        Canned{status: 200, headers: {}, body: ""}
    ]);
    def c as Client init authed($f);
    # longer than one 64 KiB stream piece
    testing.assertEqual(len(downloadBytes($c, "A1")), 140000);
    testing.assertEqual(len(downloadBytes($c, "A2")), 0);
    def seen as list of Seen init finish($f);
    testing.assertEqual($seen[1].path, "/v1.0/me/drive/items/A2/content");
}

func testDownloadBytesCap() {
    def dl as Fake init host([Canned{status: 200, headers: {}, body: strings.replicate("x", 100)}]);
    def f as Fake init fake([bare(302, {"Location": $dl.url + "/dl"})]);
    def o as DownloadOptions;
    $o.maxBytes = 10;
    try {
        downloadBytesWith(authed($f), "A1", $o);
        missed();
    } catch (e) {
        testing.assertContains(kindOf($e, "limit"), "onedrive: GET download URL");
    }
    finish($f);
    finish($dl);
    $o.maxBytes = -1;
    try {
        downloadBytesWith(authed($f), "A1", $o);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "DownloadOptions.maxBytes");
    }
    testing.assertEqual(BYTES_LIMIT, 67108864);
}

func testDownloadBytesRefusals() {
    def nf as Canned init refusal(404, "itemNotFound");
    def f as Fake init fake([$nf, bare(302, {"Location": "http://example.com/dl"})]);
    def c as Client init authed($f);
    try {
        downloadBytes($c, "A1");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 404);
        testing.assertEqual($e.code, "itemNotFound");
    }
    try {
        downloadBytes($c, "A1");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not https");
    }
    finish($f);
}

# --- uploads -----------------------------------------------------------------------------

func testSimpleUploads() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def f as Fake init fake([
        reply(201, ITEM),
        ok(ITEM),
        reply(409, '{"error":{"code":"nameAlreadyExists"}}')
    ]);
    def c as Client init authed($f);
    def it as Item init putBytes($c, encoding.encode("utf-8", "hello"), "/docs/a b.txt");
    testing.assertEqual($it.id, "A1");
    def src as string init sample($dir, 1000);
    def o as UploadOptions;
    $o.conflict = "replace";
    uploadWith($c, $src, "/docs/s.bin", $o);
    try {
        upload($c, $src, "/docs/s.bin");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 409);
        testing.assertEqual($e.code, "nameAlreadyExists");
    }
    def seen as list of Seen init finish($f);
    testing.assertEqual($seen[0].method, "PUT");
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root:/docs/a b.txt:/content");
    testing.assertEqual($seen[0].query, "@microsoft.graph.conflictBehavior=fail");
    testing.assertEqual($seen[0].contentType, "application/octet-stream");
    testing.assertEqual(textOf($seen[0]), "hello");
    testing.assertEqual($seen[1].query, "@microsoft.graph.conflictBehavior=replace");
    testing.assertEqual(len($seen[1].body), 1000);
    testing.assertEqual($seen[1].body, fs.readBytes($src));
    $o.conflict = "overwrite";
    try {
        putBytesWith($c, $seen[0].body, "/docs/x", $o);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "conflict");
    }
    try {
        putBytes($c, binary.make(SIMPLE_UPLOAD_LIMIT + 1), "/x");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "at most 4194304");
    }
    for (def bad in ["/", "A1", "/a/"]) {
        try {
            putBytes($c, $seen[0].body, $bad);
            missed();
        } catch (e) {
            testing.assertEqual(odOf($e).status, 0);
        }
    }
}

/**
 * The reply that opens an upload session on a fake host.
 *
 * @param up {Fake} the upload host
 * @return {Canned} the reply
 */
func sessionReply(up as Fake) {
    return ok('{"uploadUrl":"' + $up.url +
        '/up/s1?sig=x","expirationDateTime":"2026-12-08T00:00:00Z",' +
        '"nextExpectedRanges":["0-"]}');
}

/**
 * Upload options for a session of 320 KiB fragments.
 *
 * @return {UploadOptions} the options
 */
func sessionOptions() {
    def o as UploadOptions;
    $o.fragmentBytes = FRAGMENT_UNIT;
    $o.useSession = true;
    return $o;
}

func testUploadSessionFragments() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def src as string init sample($dir, 716800);
    def up as Fake init host([
        reply(202, '{"nextExpectedRanges":["327680-"]}'),
        reply(202, '{"nextExpectedRanges":["655360-716799"]}'),
        reply(201, ITEM)
    ]);
    def f as Fake init fake([sessionReply($up)]);
    def it as Item init uploadWith(authed($f), $src, "/docs/big.bin", sessionOptions());
    def seen as list of Seen init finish($f);
    def puts as list of Seen init finish($up);
    testing.assertEqual($it.id, "A1");
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root:/docs/big.bin:/createUploadSession");
    testing.assertEqual(textOf($seen[0]), '{"item":{"@microsoft.graph.conflictBehavior":"fail"}}');
    testing.assertEqual($puts[0].range, "bytes 0-327679/716800");
    testing.assertEqual($puts[1].range, "bytes 327680-655359/716800");
    testing.assertEqual($puts[2].range, "bytes 655360-716799/716800");
    testing.assertEqual(len($puts[0].body), 327680);
    testing.assertEqual(len($puts[2].body), 61440);
    def all as bytes init fs.readBytes($src);
    testing.assertEqual($puts[1].body, $all[327680..655360]);
    for (def p in $puts) {
        testing.assertEqual($p.auth, "");
        testing.assertEqual($p.method, "PUT");
        testing.assertEqual($p.query, "sig=x");
    }
}

func testUploadSessionResumesAfterAFailedFragment() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def src as string init sample($dir, 716800);
    def up as Fake init host([
        reply(202, '{"nextExpectedRanges":["327680-"]}'),
        reply(500, '{"error":{"code":"generalException"}}'),
        ok('{"expirationDateTime":"2026-12-08T00:00:00Z","nextExpectedRanges":["327680-"]}'),
        reply(202, '{"nextExpectedRanges":["655360-"]}'),
        reply(201, ITEM)
    ]);
    def f as Fake init fake([sessionReply($up)]);
    uploadWith(authed($f), $src, "/docs/big.bin", sessionOptions());
    finish($f);
    def got as list of Seen init finish($up);
    testing.assertEqual($got[1].range, "bytes 327680-655359/716800");
    testing.assertEqual($got[2].method, "GET");
    testing.assertEqual($got[2].auth, "");
    testing.assertEqual($got[3].range, "bytes 327680-655359/716800");
    testing.assertEqual($got[4].range, "bytes 655360-716799/716800");
}

func testUploadSessionIsCancelledOnFailure() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def src as string init sample($dir, 400000);
    def up as Fake init host([
        reply(500, '{"error":{"code":"generalException"}}'),
        ok('{"nextExpectedRanges":["0-"]}'),
        reply(503, '{"error":{"code":"serviceNotAvailable"}}'),
        bare(204, {})
    ]);
    def f as Fake init fake([sessionReply($up)]);
    def o as Options init quick();
    $o.maxAttempts = 2;
    try {
        uploadWith(withOptions(authed($f), $o), $src, "/docs/big.bin", sessionOptions());
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 503);
        testing.assertEqual($e.code, "serviceNotAvailable");
        testing.assertEqual(
            $e.message,
            "onedrive: PUT upload session: HTTP 503: serviceNotAvailable");
    }
    finish($f);
    def got as list of Seen init finish($up);
    testing.assertEqual($got[3].method, "DELETE");
    testing.assertEqual($got[3].query, "sig=x");
    testing.assertEqual($got[3].auth, "");
}

func testSessionByHand() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def src as string init sample($dir, 400000);
    def up as Fake init host([
        ok('{"nextExpectedRanges":["327680-399999"]}'),
        reply(201, ITEM),
        bare(204, {}),
        reply(404, '{"error":{"code":"itemNotFound"}}')
    ]);
    def f as Fake init fake([sessionReply($up)]);
    def c as Client init authed($f);
    def s as UploadSession init createSession($c, "/docs/big.bin", sessionOptions());
    testing.assertEqual($s.nextRanges, ["0-"]);
    testing.assertEqual($s.expiration, "2026-12-08T00:00:00Z");
    def it as Item init resume($c, $s, $src, sessionOptions());
    testing.assertEqual($it.id, "A1");
    cancelSession($c, $s);
    try {
        sessionStatus($c, $s);
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 404);
    }
    finish($f);
    def got as list of Seen init finish($up);
    testing.assertEqual($got[1].range, "bytes 327680-399999/400000");
    def empty as string init $dir + "/empty";
    fs.writeString($empty, "");
    try {
        uploadWith($c, $empty, "/docs/e", sessionOptions());
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "empty file");
    }
    try {
        upload($c, $dir + "/missing", "/docs/e");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not a regular file");
    }
}

func testSessionRefusesAForeignUploadUrl() {
    def f as Fake init fake([
        ok('{"uploadUrl":"http://example.com/up","nextExpectedRanges":["0-"]}')
    ]);
    try {
        createSession(authed($f), "/a.bin", sessionOptions());
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "upload URL is not https");
    }
    finish($f);
}

# --- delta --------------------------------------------------------------------------------

func testDeltaPagesAndReset() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def base as string init "http://" + httpd.address($srv) + "/v1.0";
    def replies as list of Canned init [
        ok('{"value":[' + FOLDER + '],"@odata.nextLink":"' + $base +
            '/me/drive/root/delta?token=p2"}'),
        ok('{"value":[' + ITEM + ',{"id":"G1","deleted":{}}],"@odata.deltaLink":"' + $base +
            '/me/drive/root/delta?token=d1"}'),
        Canned{
            status: 410,
            headers: {
                "Content-Type": "application/json",
                "Location": $base + "/me/drive/root/delta?token=r"
            },
            body: '{"error":{"code":"resyncRequired"}}'
        },
        ok('{"value":[' + ITEM + '],"@odata.deltaLink":"' + $base +
            '/me/drive/root/delta?token=d2"}'),
        reply(410, '{"error":{"code":"resyncRequired"}}'),
        ok('{"value":[],"@odata.deltaLink":"' + $base + '/me/drive/root/delta?token=d3"}'),
        ok('{"value":[],"@odata.deltaLink":"' + $base + '/me/drive/root/delta?token=d4"}')
    ];
    def t as task of list of Seen init spawn {
        return serve($srv, $replies, false);
    };
    def h as Fake init Fake{srv: $srv, url: "http://" + httpd.address($srv), t: $t};
    def c as Client init authed($h);
    def first as Delta init delta($c, "");
    testing.assertEqual(len($first.items), 3);
    testing.assertTrue($first.items[2].deleted);
    testing.assertFalse($first.reset);
    testing.assertEqual($first.deltaLink, $base + "/me/drive/root/delta?token=d1");
    def second as Delta init delta($c, $first.deltaLink);
    testing.assertTrue($second.reset);
    testing.assertEqual(len($second.items), 1);
    testing.assertEqual($second.deltaLink, $base + "/me/drive/root/delta?token=d2");
    def third as Delta init delta($c, $second.deltaLink);
    testing.assertTrue($third.reset);
    testing.assertEqual(deltaLatest($c), $base + "/me/drive/root/delta?token=d4");
    def seen as list of Seen init finish($h);
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root/delta");
    testing.assertEqual($seen[1].query, "token=p2");
    testing.assertEqual($seen[2].query, "token=d1");
    testing.assertEqual($seen[3].query, "token=r");
    testing.assertEqual($seen[5].path, "/v1.0/me/drive/root/delta");
    testing.assertEqual($seen[5].query, "");
    testing.assertEqual($seen[6].query, "token=latest");
    try {
        delta($c, "https://evil.example/v1.0/me/drive/root/delta?token=x");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not under the Graph URL");
    }
}

func testDeltaPageWithoutLinks() {
    def f as Fake init fake([ok('{"value":[]}')]);
    try {
        delta(authed($f), "");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "neither a next link nor a delta link");
    }
    finish($f);
}

# --- sharing -------------------------------------------------------------------------------

def const LINK as string init '{"id":"P-1","roles":["read"],"hasPassword":true,' +
    '"expirationDateTime":"2027-01-31T00:00:00Z",' +
    '"link":{"type":"view","scope":"anonymous","webUrl":"https://1drv.ms/x"}}';

def const GRANT as string init '{"id":"P-2","roles":["write"],' +
    '"grantedToV2":{"user":{"email":"bob@example.com","displayName":"Bob"}}}';

func testSharing() {
    def f as Fake init fake([
        reply(201, LINK),
        ok('{"value":[' + LINK + ',' + GRANT + ',{"id":"P-3","roles":["read"],' +
            '"invitation":{"email":"eve@example.com"}}]}'),
        bare(204, {}),
        ok('{"value":[' + GRANT + ']}'),
        ok('{"value":[' + GRANT + ']}'),
        reply(201, LINK)
    ]);
    def c as Client init authed($f);
    def o as LinkOptions;
    $o.scope = "anonymous";
    $o.expiration = "2027-01-31T00:00:00Z";
    $o.password = "pw";
    def link as Permission init createLinkWith($c, "/docs/a b.txt", "view", $o);
    testing.assertEqual($link.linkUrl, "https://1drv.ms/x");
    testing.assertEqual($link.linkScope, "anonymous");
    testing.assertTrue($link.hasPassword);
    def all as list of Permission init permissions($c, "A1");
    testing.assertEqual(len($all), 3);
    testing.assertEqual($all[1].grantedTo, "bob@example.com");
    testing.assertEqual($all[1].roles, ["write"]);
    testing.assertEqual($all[2].grantedTo, "eve@example.com");
    deletePermission($c, "A1", "P-1");
    def granted as list of Permission init invite($c, "A1", ["bob@example.com"], "write");
    testing.assertEqual($granted[0].id, "P-2");
    def inv as InviteOptions;
    $inv.message = "have a look";
    $inv.noSignIn = true;
    inviteWith($c, "A1", ["bob@example.com", "eve@example.com"], "read", $inv);
    createLink($c, "A1", "edit");
    def seen as list of Seen init finish($f);
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root:/docs/a b.txt:/createLink");
    testing.assertEqual(
        textOf($seen[0]),
        '{"type":"view","scope":"anonymous","expirationDateTime":"2027-01-31T00:00:00Z",' +
            '"password":"pw"}');
    testing.assertEqual($seen[2].method, "DELETE");
    testing.assertEqual($seen[2].path, "/v1.0/me/drive/items/A1/permissions/P-1");
    testing.assertEqual(
        textOf($seen[3]),
        '{"recipients":[{"email":"bob@example.com"}],"roles":["write"],"requireSignIn":true,' +
            '"sendInvitation":true}');
    testing.assertEqual(
        textOf($seen[4]),
        '{"recipients":[{"email":"bob@example.com"},{"email":"eve@example.com"}],' +
            '"roles":["read"],"requireSignIn":false,' +
            '"sendInvitation":true,"message":"have a look"}');
    testing.assertEqual(textOf($seen[5]), '{"type":"edit"}');
}

func testSharingInputIsChecked() {
    def c as Client init withGraphUrl(
        client(config("common", "cid", ""), tok("at", 0)),
        "http://127.0.0.1:1/v1.0");
    def o as LinkOptions;
    try {
        createLink($c, "A1", "own");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "link type");
    }
    $o.scope = "world";
    try {
        createLinkWith($c, "A1", "view", $o);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "link scope");
    }
    $o.scope = "";
    $o.expiration = "2027-01-31";
    try {
        createLinkWith($c, "A1", "view", $o);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "ISO 8601");
    }
    def inv as InviteOptions;
    def bads as list of list of string init [["bob"], ["bob@example"], ["a b@example.com"], []];
    for (def bad in $bads) {
        try {
            inviteWith($c, "A1", $bad, "read", $inv);
            missed();
        } catch (e) {
            testing.assertEqual(odOf($e).status, 0);
        }
    }
    try {
        invite($c, "A1", ["bob@example.com"], "owner");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "role");
    }
    $inv.noSignIn = true;
    $inv.noNotification = true;
    try {
        inviteWith($c, "A1", ["bob@example.com"], "read", $inv);
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "not both");
    }
    try {
        deletePermission($c, "A1", "a/b");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "permission id");
    }
}

# --- versions -------------------------------------------------------------------------------

func testVersions() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def dl as Fake init host([
        Canned{status: 200, headers: {}, body: "v1"},
        Canned{status: 200, headers: {}, body: "v2!"}
    ]);
    def f as Fake init fake([
        ok('{"value":[{"id":"2.0","size":3,"lastModifiedDateTime":"2026-02-01T00:00:00Z",' +
            '"lastModifiedBy":{"user":{"displayName":"Ada"}}},{"id":"1.0","size":2}]}'),
        bare(302, {"Location": $dl.url + "/v/1"}),
        bare(302, {"Location": $dl.url + "/v/2"}),
        bare(204, {})
    ]);
    def c as Client init authed($f);
    def vs as list of Version init versions($c, "/docs/a b.txt");
    testing.assertEqual(len($vs), 2);
    testing.assertEqual($vs[0].modifiedBy, "Ada");
    testing.assertEqual($vs[1].id, "1.0");
    testing.assertEqual(downloadVersion($c, "A1", "1.0", $dir + "/v1"), 2);
    def o as DownloadOptions;
    $o.maxBytes = 3;
    testing.assertEqual(downloadVersionWith($c, "A1", "2.0", $dir + "/v2", $o), 3);
    restoreVersion($c, "A1", "1.0");
    def seen as list of Seen init finish($f);
    def got as list of Seen init finish($dl);
    testing.assertEqual(fs.readString($dir + "/v1"), "v1");
    testing.assertEqual($seen[0].path, "/v1.0/me/drive/root:/docs/a b.txt:/versions");
    testing.assertEqual($seen[1].path, "/v1.0/me/drive/items/A1/versions/1.0/content");
    testing.assertEqual($seen[3].method, "POST");
    testing.assertEqual($seen[3].path, "/v1.0/me/drive/items/A1/versions/1.0/restoreVersion");
    testing.assertEqual($got[0].auth, "");
    try {
        restoreVersion($c, "A1", "1 0");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "version id");
    }
}

# --- throttling and errors -----------------------------------------------------------------

func testThrottledRequestIsRetried() {
    def f as Fake init fake([
        Canned{
            status: 429,
            headers: {"Retry-After": "0"},
            body: '{"error":{"code":"activityLimitReached"}}'
        },
        bare(503, {}),
        ok(ITEM)
    ]);
    def it as Item init item(authed($f), "A1");
    def seen as list of Seen init finish($f);
    testing.assertEqual($it.id, "A1");
    testing.assertEqual(len($seen), 3);
}

func testThrottlingGivesUpPastTheDeadline() {
    def f as Fake init fake([
        Canned{
            status: 429,
            headers: {
                "Retry-After": "300",
                "request-id": "rid-9",
                "Content-Type": "application/json"
            },
            body: '{"error":{"code":"activityLimitReached","message":"slow down"}}'
        }
    ]);
    try {
        item(authed($f), "A1");
        missed();
    } catch (e) {
        def x as OneDriveError init odOf($e);
        testing.assertEqual($x.status, 429);
        testing.assertEqual($x.code, "activityLimitReached");
        testing.assertEqual($x.requestId, "rid-9");
        testing.assertEqual($x.retryAfter, 300000);
        testing.assertEqual(
            $x.message,
            "onedrive: GET /me/drive/items/A1: HTTP 429: activityLimitReached: slow down");
    }
    testing.assertEqual(len(finish($f)), 1);
}

func testThrottlingGivesUpAfterTheAttempts() {
    def f as Fake init fake([bare(503, {}), bare(503, {})]);
    def o as Options init quick();
    $o.maxAttempts = 2;
    try {
        item(withOptions(authed($f), $o), "A1");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 503);
        testing.assertEqual($e.retryAfter, 0);
        testing.assertEqual($e.code, "");
    }
    testing.assertEqual(len(finish($f)), 2);
}

func testRefusalFields() {
    def f as Fake init fake([
        refusal(403, "accessDenied"),
        Canned{status: 500, headers: {}, body: "<html>"}
    ]);
    def c as Client init authed($f);
    try {
        item($c, "A1");
        missed();
    } catch (e) {
        def x as OneDriveError init odOf($e);
        testing.assertEqual($x.status, 403);
        testing.assertEqual($x.code, "accessDenied");
        testing.assertEqual($x.requestId, "body-rid");
        testing.assertEqual($x.retryAfter, 0);
    }
    try {
        item($c, "A1");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).message, "onedrive: GET /me/drive/items/A1: HTTP 500");
    }
    finish($f);
}

func testRetryWait() {
    def c as Client init client(config("common", "cid", ""), tok("at", 0));
    def now as int init nowMs();
    testing.assertEqual(retryWait($c, {}, 1, $now), 1000);
    testing.assertEqual(retryWait($c, {}, 3, $now), 4000);
    testing.assertEqual(retryWait($c, {"retry-after": "7"}, 1, $now), 7000);
    testing.assertEqual(
        retryWait($c, {"retry-after": "Wed, 21 Oct 2026 07:28:00 GMT"}, 1, $now),
        1000);
    testing.assertEqual(retryWait($c, {}, MAX_ATTEMPTS, $now), -1);
    testing.assertEqual(retryWait($c, {"retry-after": "121"}, 1, $now), -1);
    testing.assertEqual(backoffMs($c, 30), 30000);
}

func testNetworkFailurePassesThrough() {
    def c as Client init withGraphUrl(
        client(config("common", "cid", ""), tok("at", 0)),
        "http://127.0.0.1:1/v1.0");
    try {
        item($c, "A1");
        missed();
    } catch (e) {
        testing.assertEqual($e.kind, "net");
    }
}

func testUrlErrorsHideThePassword() {
    def f as Fake init fake([]);
    def c as Client init authed($f);
    finish($f);
    for (def bad in ["https://me:hunter2@graph.example.com", "ftp://me:hun/ter2@x"]) {
        try {
            withGraphUrl($c, $bad);
            missed();
        } catch (e) {
            testing.assertFalse(strings.contains(odOf($e).message, "ter2"));
        }
        try {
            configAt($bad, "common", "cid", "", SCOPE_FILES);
            missed();
        } catch (e) {
            testing.assertFalse(strings.contains(odOf($e).message, "ter2"));
        }
    }
    try {
        copyStatus($c, "http://monitor.example.com/s3cret");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).message, "onedrive: the monitor URL is not https");
    }
}

func testAnIntegerOutsideInt64IsRefused() {
    def f as Fake init fake([ok('{"id":"A1","name":"a","size":92233720368547758070}')]);
    try {
        item(authed($f), "A1");
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "/size is out of range");
    }
    finish($f);
}

func testPermissionsAndVersionsFollowPages() {
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def url as string init "http://" + httpd.address($srv);
    def more as string init '"@odata.nextLink":"' + $url + '/v1.0/more?$skiptoken=2"';
    def replies as list of Canned init [
        ok('{"value":[{"id":"p1"}],' + $more + '}'),
        ok('{"value":[{"id":"p2"}]}'),
        ok('{"value":[{"id":"2.0"}],' + $more + '}'),
        ok('{"value":[{"id":"1.0"}]}'),
        ok('{"value":[],' + $more + '}'),
        ok('{"value":[],' + $more + '}')
    ];
    def t as task of list of Seen init spawn {
        return serve($srv, $replies, false);
    };
    def f as Fake init Fake{srv: $srv, url: $url, t: $t};
    def c as Client init authed($f);
    def ps as list of Permission init permissions($c, "A1");
    testing.assertEqual(len($ps), 2);
    testing.assertEqual($ps[1].id, "p2");
    def vs as list of Version init versions($c, "A1");
    testing.assertEqual(len($vs), 2);
    testing.assertEqual($vs[1].id, "1.0");
    $c.options.maxPages = 2;
    try {
        versions($c, "A1");
        missed();
    } catch (e) {
        testing.assertContains(kindOf($e, "limit"), "more than 2 pages");
    }
    testing.assertEqual(finish($f)[1].query, "$skiptoken=2");
}

func testUploadRefusalNotUtf8KeepsTheStatus() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def src as string init sample($dir, 10);
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def t as task of null init spawn {
        def req as httpd.Request init httpd.accept($srv);
        def junk as bytes;
        for (def b in [255, 254, 60]) {
            $junk[] = $b;
        }
        httpd.respond($req, 507, $junk);
        return null;
    };
    def unused as Fake init fake([]);
    def c as Client init withGraphUrl(authed($unused), "http://" + httpd.address($srv));
    finish($unused);
    try {
        upload($c, $src, "/a.bin");
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 507);
    }
    task.wait($t);
    httpd.shutdown($srv);
}

# A service that takes a fragment but asks for the same range again.
func testUploadSessionWithoutProgressGivesUp() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def src as string init sample($dir, 716800);
    def stuck as Canned init reply(202, '{"nextExpectedRanges":["0-"]}');
    # the last reply answers the cancel, or a fifth fragment
    def up as Fake init host([$stuck, $stuck, $stuck, $stuck, bare(204, {})]);
    def f as Fake init fake([sessionReply($up)]);
    try {
        uploadWith(authed($f), $src, "/docs/big.bin", sessionOptions());
        missed();
    } catch (e) {
        testing.assertContains(odOf($e).message, "keeps asking for the range \"0-\"");
    }
    finish($f);
    testing.assertEqual(finish($up)[4].method, "DELETE");
}

func testUploadSessionRefusesALongRetryAfter() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def src as string init sample($dir, 716800);
    def up as Fake init host([bare(503, {"Retry-After": "2"}), bare(204, {})]);
    def f as Fake init fake([sessionReply($up)]);
    def c as Client init authed($f);
    $c.options.retryDeadlineMs = 1000;
    try {
        uploadWith($c, $src, "/docs/big.bin", sessionOptions());
        missed();
    } catch (e) {
        testing.assertEqual(odOf($e).status, 503);
        testing.assertEqual($e.retryAfter, 2000);
    }
    finish($f);
    testing.assertEqual(finish($up)[1].method, "DELETE");
}

func testAFailedTempFileClosesTheStream() {
    def f as Fake init fake([ok(strings.replicate("b", 8000000))]);
    def o as http.Options;
    def s as http.Stream init http.openStream("GET", $f.url + "/x", {}, "", $o);
    try {
        saveStream($s, "/no/such/folder/x", "GET x");
        missed();
    } catch (e) {
        testing.assertNotEqual($e.kind, "test");
    }
    try {
        def r as http.StreamRead init http.readStream($s);
        while (not $r.done) {
            $r = http.readStream($r.stream);
        }
        missed();
    } catch (e) {
        testing.assertNotEqual($e.kind, "test");
    }
    finish($f);
}

# The items of many pages cost one copy each, not one per page.
func testListingManyPagesIsLinear() {
    def one as string init '{"id":"A","name":"a"}';
    def rows as list of string init [];
    for (def i in 0..100) {
        $rows[] = $one;
    }
    def body as string init '{"value":[' + strings.join($rows, ",") + ']';
    def srv as httpd.Server init httpd.listen("127.0.0.1:0");
    def url as string init "http://" + httpd.address($srv);
    def t as task of null init spawn {
        for (def i in 0..200) {
            def req as httpd.Request init httpd.accept($srv);
            def tail as string init '}';
            if ($i < 199) {
                $tail = ',"@odata.nextLink":"' + $url + '/v1.0/n"}';
            }
            httpd.respond($req, 200, $body + $tail);
        }
        return null;
    };
    def unused as Fake init fake([]);
    def c as Client init withGraphUrl(authed($unused), $url + "/v1.0");
    finish($unused);
    # in a task, so the budget does not reach the other tests
    def run as task of int init spawn {
        task.setAllocBudget(600000000);
        return len(children($c, "/"));
    };
    testing.assertEqual(task.wait($run), 20000);
    task.wait($t);
    httpd.shutdown($srv);
}

/**
 * Answer every connection with the same raw bytes, until the listener is
 * closed.
 *
 * @param l {net.Listener} the listener
 * @param answer {string} what to write after reading the request
 * @return {int} the connections served
 */
func serveRaw(l as net.Listener, answer as string) {
    def n as int init 0;
    while (true) {
        def conn as net.Conn;
        try {
            $conn = net.accept($l);
        } catch (e) {
            return $n;
        }
        $n = $n + 1;
        net.readBytes($conn, 65536);
        net.writeBytes($conn, encoding.encode("utf-8", $answer));
        net.close($conn);
    }
    return $n;
}

# A reply `http` cannot read is a OneDriveError, not an interpreter fault: a
# bad head for a request and a stream, a bad chunk while a body is read.
func testAMalformedReplyIsAOneDriveError() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    def head as string init "HTTP/1.1 200 OK\r\nContent-Length: abc\r\n\r\n";
    def chunk as string init "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n";
    for (def answer in [$head, $chunk]) {
        def l as net.Listener init net.listen("127.0.0.1:0");
        def t as task of int init spawn {
            return serveRaw($l, $answer);
        };
        def later as int init time.unix(time.now()) + 3600;
        def url as string init "http://" + net.address($l);
        def c as Client init withGraphUrl(
            client(configAt($url, "common", "cid", "", SCOPE_FILES), tok("at-1", $later)),
            $url + "/v1.0");
        for (def verb in ["item", "download", "downloadBytes"]) {
            try {
                if ($verb == "item") {
                    item($c, "/a.txt");
                } elseif ($verb == "download") {
                    download($c, "/a.txt", $dir + "/a.txt");
                } else {
                    downloadBytes($c, "/a.txt");
                }
                missed();
            } catch (e) {
                testing.assertEqual(odOf($e).status, 0);
                testing.assertContains($e.message, "onedrive: GET ");
            }
        }
        net.close($l);
        task.wait($t);
    }
    testing.assertEqual(fs.list($dir), []);
}

func testDotIdsAreRefused() {
    for (def bad in [".", "..", "..."]) {
        try {
            checkId($bad, "item id");
            missed();
        } catch (e) {
            testing.assertContains(odOf($e).message, "not a valid item id");
        }
    }
    testing.assertEqual(checkId("01.AB..", "item id"), "01.AB..");
}

# A rename that fails leaves nothing beside the destination.
func testAFailedRenameLeavesNoTemporaryFile() {
    def dir as string init scratch();
    defer fs.removeAll($dir);
    fs.mkdir($dir + "/taken");
    def f as Fake init fake([Canned{status: 200, headers: {}, body: "hello"}]);
    def s as http.Stream init opened(authed($f), $f.url + "/x", false, 100, "GET /x");
    try {
        saveStream($s, $dir + "/taken", "GET /x");
        missed();
    } catch (e) {
        testing.assertContains($e.message, "rename");
    }
    finish($f);
    testing.assertEqual(fs.list($dir), ["taken"]);
}
