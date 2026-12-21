using Toybox.Application;
using Toybox.Test;
using Toybox.WatchUi;

// Real bitmap storage and lifecycle, with only the phone link substituted.
(:test)
class CoverHarness extends BookCover {
    var reply;
    var endpoint;
    var query;
    var imageOptions;
    var connected = true;
    var sent = 0;
    function initialize(id) { BookCover.initialize(id); }
    function phoneConnected() { return connected; }
    function send(url, params, options, cb) {
        sent += 1;
        reply = cb;
        endpoint = url;
        query = params;
        imageOptions = options;
    }
}

(:test)
function coverWaitsForQueueAndSurvivesOffline(logger) {
    PodcastFixtures.clear();
    AbsApi.saveLogin("https://example.org/shelf", "test-key");
    var id = PodcastFixtures.MANUAL;
    var cover = new CoverHarness(id);
    cover.begin();
    Test.assertEqual(cover.sent, 1);
    Test.assertEqual(cover.endpoint, "https://example.org/shelf/cover");
    Test.assertEqual(cover.query["item"], id);
    Test.assertEqual(cover.query["token"], "test-key");
    Test.assertEqual(cover.query["w"], cover.imageOptions[:maxWidth].toString());
    Test.assertEqual(cover.imageOptions[:maxHeight], cover.imageOptions[:maxWidth]);
    Test.assert(cover.imageOptions[:maxWidth] <= 80);
    var art = WatchUi.loadResource(Rez.Drawables.bookIcon);
    cover.reply.invoke(200, art);
    Test.assertMessage(BookStore.art(id) == null, "backing out must not leave a bitmap");
    Test.assertMessage(Downloads.queue(id, 100, PodcastFixtures.files(), false) == null, "queued");
    cover.saveIfOwned();
    AbsApi.logout();
    Test.assertEqual(BookStore.art(id).getWidth(), art.getWidth());
    AbsApi.saveLogin("https://example.org/shelf", "test-key");
    var cached = new CoverHarness(id);
    cached.begin();
    Test.assertEqual(cached.sent, 0);
    JobStore.remove(id);
    BookStore.dropArtIfUnindexed(id);
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    AbsApi.logout();
    PodcastFixtures.clear();
    return true;
}

(:test)
function coverRetriesFromDownloadedBookAndIgnoresLateReplies(logger) {
    PodcastFixtures.clear();
    var id = PodcastFixtures.MANUAL;
    PodcastFixtures.downloaded(id, false);
    AbsApi.saveLogin("https://example.org/shelf", "test-key");
    var art = WatchUi.loadResource(Rez.Drawables.bookIcon);
    var failed = new CoverHarness(id);
    failed.begin();
    Test.assertEqual(failed.sent, 1);
    failed.reply.invoke(404, null);
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    var changed = new CoverHarness(id);
    changed.begin();
    AbsApi.saveLogin("https://example.org/shelf", "other-user");
    changed.reply.invoke(200, art);
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    AbsApi.saveLogin("https://example.org/shelf", "test-key");
    var ok = new CoverHarness(id);
    ok.begin();
    ok.reply.invoke(200, art);
    Test.assertEqual(BookStore.art(id).getHeight(), art.getHeight());
    PodcastFixtures.clear();
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    PodcastFixtures.downloaded(id, false);
    var late = new CoverHarness(id);
    late.begin();
    PodcastFixtures.clear();
    late.reply.invoke(200, art);
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    AbsApi.logout();
    return true;
}

(:test)
function coverSkipsPhonelessAndProxyRequests(logger) {
    AbsApi.saveLogin("https://example.org/shelf", "test-key");
    var cover = new CoverHarness(PodcastFixtures.MANUAL);
    cover.connected = false;
    cover.begin();
    Test.assertEqual(cover.sent, 0);
    cover.connected = true;
    ProxyHeader.save("X-Access", "secret");
    cover.begin();
    Test.assertEqual(cover.sent, 0);
    ProxyHeader.save("", null);
    AbsApi.logout();
    return true;
}

(:test)
class CoverPlayer extends PlayerArt {
    var shown;
    var calls = 0;
    function initialize(id) { PlayerArt.initialize(id); }
    function setArt(image) {
        shown = image;
        calls += 1;
    }
}

(:test)
function playerPicksUpLateCoverWithoutReloadingEveryPart(logger) {
    DeleteFixtures.clear();
    var id = DeleteFixtures.BOOK;
    DeleteFixtures.downloaded(id, 3, 0);
    var player = new CoverPlayer(id);
    player.show();
    Test.assertMessage(player.shown == null, "default while the request is outstanding");
    var art = WatchUi.loadResource(Rez.Drawables.bookIcon);
    BookStore.saveArt(BookStore.artKey(id), art);
    player.show();
    Test.assertMessage(player.shown != null, "pick up the bitmap on the next part");
    var calls = player.calls;
    player.show();
    Test.assertEqual(player.calls, calls);
    DeleteFixtures.clear();
    return true;
}
