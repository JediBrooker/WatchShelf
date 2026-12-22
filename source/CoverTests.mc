using Toybox.Application;
using Toybox.Test;
using Toybox.Communications;
using Toybox.WatchUi;

// Real bitmap storage and lifecycle, with only the phone link substituted.
(:test)
class CoverHarness extends BookCover {
    var ticketReply;
    var ticketUrl;
    var ticketBody;
    var ticketOptions;
    var reply;
    var endpoint;
    var query;
    var imageOptions;
    var connected = true;
    var sent = 0;
    function initialize(id) { BookCover.initialize(id); }
    function phoneConnected() { return connected; }
    function requestTicket(url, body, options, cb) {
        ticketUrl = url;
        ticketBody = body;
        ticketOptions = options;
        ticketReply = cb;
    }
    function grant() {
        Test.assertMessage(ticketReply != null, "request a ticket first");
        ticketReply.invoke(200, { "ticket" => "bd0ae036-f6ee-485f-8f80-f13b27138deb" });
    }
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
    Test.assertEqual(cover.sent, 0);
    Test.assertEqual(cover.ticketUrl, "https://example.org/shelf/cover-ticket");
    Test.assertEqual(cover.ticketBody["item"], id);
    Test.assertEqual(cover.ticketBody["token"], "test-key");
    Test.assertEqual(cover.ticketOptions[:method], Communications.HTTP_REQUEST_METHOD_POST);
    cover.grant();
    Test.assertEqual(cover.sent, 1);
    Test.assertEqual(cover.endpoint, "https://example.org/shelf/cover");
    Test.assertEqual(cover.query.size(), 1);
    Test.assertEqual(cover.query["ticket"], "bd0ae036-f6ee-485f-8f80-f13b27138deb");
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
    Test.assertMessage(cached.ticketReply == null, "cached art needs no ticket");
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
    failed.grant();
    Test.assertEqual(failed.sent, 1);
    failed.reply.invoke(404, null);
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    var changed = new CoverHarness(id);
    changed.begin();
    changed.grant();
    AbsApi.saveLogin("https://example.org/shelf", "other-user");
    changed.reply.invoke(200, art);
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    AbsApi.saveLogin("https://example.org/shelf", "test-key");
    var ok = new CoverHarness(id);
    ok.begin();
    ok.grant();
    ok.reply.invoke(200, art);
    Test.assertEqual(BookStore.art(id).getHeight(), art.getHeight());
    PodcastFixtures.clear();
    Test.assertMessage(BookStore.art(id) == null, "no cached art");
    PodcastFixtures.downloaded(id, false);
    var late = new CoverHarness(id);
    late.begin();
    late.grant();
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
    Test.assertMessage(cover.ticketReply == null, "offline");
    cover.connected = true;
    ProxyHeader.save("X-Access", "secret");
    cover.begin();
    Test.assertEqual(cover.sent, 0);
    Test.assertMessage(cover.ticketReply == null, "protected proxy");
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
    BookStore.saveArt(id, art);
    player.show();
    Test.assertMessage(player.shown != null, "pick up the bitmap on the next part");
    var calls = player.calls;
    player.show();
    Test.assertEqual(player.calls, calls);
    DeleteFixtures.clear();
    return true;
}

(:test)
function coverFailsClosedOnOldSidecarsOrAccountChange(logger) {
    PodcastFixtures.clear();
    var session = "ffd55413-9d7a-4fa0-a25d-42b0eb22e683";
    AbsApi.saveLogin("https://example.org/shelf", session);
    var cover = new CoverHarness(PodcastFixtures.MANUAL);
    cover.begin();
    Test.assertEqual(cover.sent, 0);
    cover.ticketReply.invoke(404, null);
    cover.ticketReply.invoke(200, { "token" => session });
    cover.ticketReply.invoke(200, { "ticket" => "" });
    cover.ticketReply.invoke(200, { "ticket" => session });
    AbsApi.saveLogin("https://example.org/shelf", "other-user");
    cover.grant();
    Test.assertEqual(cover.sent, 0);
    AbsApi.logout();
    return true;
}

(:test)
function coverCacheEvictsOldestAndReusesDeletedSpace(logger) {
    var ids = ["artA", "artB", "artC", "artD", "artE"];
    var art = WatchUi.loadResource(Rez.Drawables.bookIcon);
    for (var i = 0; i < 4; ++i) {
        BookStore.saveArt(ids[i], art);
    }
    Test.assertMessage(BookStore.art("artA") == null, "oldest cover evicted");
    BookStore.deleteBook("artC");
    BookStore.saveArt("artE", art);
    Test.assertMessage(BookStore.art("artC") == null, "deleted cover gone");
    Test.assertMessage(BookStore.art("artB") != null, "reuse free space before evicting another cover");
    Test.assertMessage(BookStore.art("artD") != null, "recent cover retained");
    Test.assertMessage(BookStore.art("artE") != null, "new cover available");
    for (var j = 0; j < ids.size(); ++j) { BookStore.deleteBook(ids[j]); }
    return true;
}

(:test)
function reclaimingCoversPreservesProgressAndDownloads(logger) {
    PodcastFixtures.clear();
    var id = PodcastFixtures.MANUAL;
    var other = PodcastFixtures.ONE;
    var art = WatchUi.loadResource(Rez.Drawables.bookIcon);
    Test.assertMessage(Downloads.queue(id, 100, PodcastFixtures.files(), false) == null, "queued");
    PodcastFixtures.downloaded(other, false);
    Progress.record(other, 123, 8, false);
    BookStore.saveArt(id, art);
    BookStore.saveArt(other, art);
    Test.assertMessage(BookStore.art(other) != null, "art available before reclaim");
    Test.assert(BookStore.clearArt());
    Test.assertMessage(BookStore.art(id) == null && BookStore.art(other) == null, "both covers reclaimed");
    Test.assertEqual(Progress.get(other)[0], 123);
    Test.assertMessage(JobStore.get(id) != null, "queue retained");
    Test.assertMessage(BookStore.count(other) > 0, "download retained");
    Test.assert(!BookStore.clearArt());
    PodcastFixtures.clear();
    return true;
}
