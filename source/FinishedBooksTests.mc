using Toybox.Application;
using Toybox.Test;

// "Remove finished books" (issue #122). The real sync, progress merge, download
// queue and batched delete run below; only transport and the pause are replaced.
// Book ids must not contain "__": that marks a podcast episode.
(:test)
module FinishedFixtures {
    const BOOK = "ws-finished-book";
    const OTHER = "ws-finished-other";

    function clear() {
        var ids = [BOOK, OTHER];
        for (var i = 0; i < ids.size(); ++i) {
            JobStore.remove(ids[i]); BookStore.removeFromIndex(ids[i]);
            BookStore.deleteBook(ids[i]); Progress.remove(ids[i]);
        }
        PodcastFixtures.clear();
        FinishedBooks.setEnabled(false);
        Application.Storage.deleteValue(FinishedBooks.EXEMPT);
        Progress.clearConflicts();
    }
    function setUp() { clear(); FinishedBooks.setEnabled(true); }
    function download(id, parts) {
        BookStore.ensureMeta(id, "Book", "Author", [parts * 180], 100);
        for (var k = 0; k < parts; ++k) { BookStore.saveChunk(id, k, "ws_fin_" + id + "_" + k); }
        BookStore.addToIndex(id);
    }
    function sync() {
        var delegate = new DeleteHarness();
        delegate.defer = false;
        delegate.onStartSync();
        return delegate;
    }
    function held(id) { return Downloads.inBookIndex(id) && (BookStore.get(id) != null); }
    function deletes() {
        var d = Application.Storage.getValue(Store.DELETE_LIST);
        return (d == null) ? 0 : d.size();
    }
}

(:test)
function finishedBooksStayWhenTheSettingIsOff(logger) {
    FinishedFixtures.clear();
    Test.assertMessage(!FinishedBooks.enabled(), "off by default");
    FinishedFixtures.download(FinishedFixtures.BOOK, 3);
    var delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(540, 200, true));
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "still on the watch");
    Test.assertMessage(!FinishedBooks.due(1000), "and no sync is asked for");
    FinishedFixtures.clear();
    return true;
}

// Finished on the phone: goes in this sync, in batches, and nothing is pushed.
(:test)
function finishedBookIsRemovedOnceTheServerConfirms(logger) {
    FinishedFixtures.setUp();
    FinishedFixtures.download(FinishedFixtures.BOOK, 45);
    FinishedFixtures.download(FinishedFixtures.OTHER, 2);
    FinishedBooks.setKept(FinishedFixtures.OTHER, false);
    var delegate = FinishedFixtures.sync();
    var first = delegate.progressWorker;
    first.respond(200, PodcastFixtures.remote(8100, 200, true));
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "waits for the whole exchange");
    first.respond(200, PodcastFixtures.remote(60, 200, false));
    Test.assertMessage(!Downloads.inBookIndex(FinishedFixtures.BOOK), "un-indexed");
    Test.assertMessage(BookStore.get(FinishedFixtures.BOOK) == null, "records gone");
    Test.assertEqual(delegate.batches, 3);
    Test.assertEqual(FinishedFixtures.deletes(), 0);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.OTHER), "an unfinished book stays");
    Test.assertEqual(Progress.get(FinishedFixtures.OTHER)[0], 60);
    // The run ends with one more exchange, for the books that are left.
    Test.assertEqual(delegate.completed, 0);
    delegate.progressWorker.respond(200, PodcastFixtures.remote(60, 200, false));
    Test.assertEqual(delegate.completed, 1);
    Test.assertEqual(first.pushes, 0);
    FinishedFixtures.clear();
    return true;
}

// Finished on the watch while offline: only after ABS has accepted it.
(:test)
function finishedBookStaysUntilItsProgressIsSent(logger) {
    FinishedFixtures.setUp();
    FinishedFixtures.download(FinishedFixtures.BOOK, 3);
    Progress.record(FinishedFixtures.BOOK, 540, 300, true);
    var delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(60, 200, false));
    delegate.progressWorker.respond(500, null);
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "push refused");

    delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(-104, null);
    Test.assertEqual(delegate.progressWorker.pushes, 0);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "server position never read");
    Test.assertEqual(delegate.completed, 1);

    Progress.record(FinishedFixtures.BOOK, 540, 300, true);
    delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(60, 200, false));
    delegate.progressWorker.respond(200, null);
    Test.assertMessage(!FinishedFixtures.held(FinishedFixtures.BOOK), "accepted");
    FinishedFixtures.clear();
    return true;
}

// Offline listening that a newer server finish displaced may still matter.
(:test)
function finishedBookStaysWhenItDisplacedLocalListening(logger) {
    FinishedFixtures.setUp();
    FinishedFixtures.download(FinishedFixtures.BOOK, 3);
    Progress.record(FinishedFixtures.BOOK, 200, 100, false);
    var delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(540, 200, true));
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "not in the same run");
    FinishedFixtures.clear();
    return true;
}

(:test)
function finishedBookStaysWhenKept(logger) {
    FinishedFixtures.setUp();
    FinishedFixtures.download(FinishedFixtures.BOOK, 3);
    FinishedBooks.setKept(FinishedFixtures.BOOK, true);
    var delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(540, 200, true));
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "kept");

    FinishedBooks.setKept(FinishedFixtures.BOOK, false);
    delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(540, 200, true));
    Test.assertMessage(!FinishedFixtures.held(FinishedFixtures.BOOK), "no longer kept");
    FinishedFixtures.clear();
    return true;
}

// The setting survives a version wipe, so the books kept from it must too.
(:test)
function finishedBookKeptBeforeAVersionWipeStays(logger) {
    FinishedFixtures.setUp();
    FinishedBooks.setKept(FinishedFixtures.BOOK, true);
    Store.wipeDownloads();
    FinishedFixtures.download(FinishedFixtures.BOOK, 3);
    var delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(540, 200, true));
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "still kept");
    FinishedFixtures.clear();
    return true;
}

// Downloading a finished book again must not end in the same sync deleting it.
(:test)
function finishedBookDownloadedAgainStaysUntilFinishedAgain(logger) {
    FinishedFixtures.setUp();
    var files = PodcastFixtures.files();
    files["progress"] = PodcastFixtures.remote(300, 200, true);
    Test.assertMessage(Downloads.queue(FinishedFixtures.BOOK, 100, files, false) == null, "queued");
    var delegate = FinishedFixtures.sync();
    var answered = 0;
    while (answered < delegate.audio) { answered += 1; delegate.callback.invoke(200, new PodcastFakeAudio()); }
    delegate.progressWorker.respond(200, PodcastFixtures.remote(300, 200, true));
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(FinishedFixtures.held(FinishedFixtures.BOOK), "ready for the reread");
    Test.assertMessage(!FinishedBooks.due(1000), "and no sync is asked for");

    delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(300, 900, true));
    Test.assertMessage(!FinishedFixtures.held(FinishedFixtures.BOOK), "finished again");
    Test.assertEqual(FinishedBooks.exemptions().size(), 0);
    FinishedFixtures.clear();
    return true;
}

// "Keep on watch" makes an automatic episode manual; this setting must not then
// be what deletes it.
(:test)
function finishedEpisodesAreNotBooks(logger) {
    FinishedFixtures.setUp();
    PodcastFixtures.downloaded(PodcastFixtures.ONE, false);
    Progress.record(PodcastFixtures.ONE, 300, 100, true);
    Test.assertEqual(FinishedBooks.candidates().size(), 0);
    var delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(300, 200, true));
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(FinishedFixtures.held(PodcastFixtures.ONE), "episode stays");
    FinishedFixtures.clear();
    return true;
}

// A finish that reached ABS live leaves nothing dirty, so the setting asks for
// the sync itself, but not over and over while ABS cannot be reached.
(:test)
function finishedBookAsksForASyncAtMostHourly(logger) {
    FinishedFixtures.setUp();
    FinishedFixtures.download(FinishedFixtures.BOOK, 3);
    var delegate = new DeleteHarness();
    Test.assertMessage(!delegate.isSyncNeeded(), "nothing finished yet");
    Progress.record(FinishedFixtures.BOOK, 540, 300, true);
    Progress.markClean(FinishedFixtures.BOOK, 300, 540, true);
    Test.assertMessage(delegate.isSyncNeeded(), "finished and sent");
    delegate = FinishedFixtures.sync();
    delegate.progressWorker.respond(-104, null);
    Test.assertEqual(delegate.completed, 1);
    Test.assertMessage(!delegate.isSyncNeeded(), "just tried");
    Test.assertMessage(FinishedBooks.due(Progress.nowSec() + PodcastSchedule.RETRY), "again in an hour");
    FinishedFixtures.clear();
    return true;
}

// Stopped part-way: the rest is an ordinary pending delete.
(:test)
function finishedBookRemovalSurvivesAStop(logger) {
    FinishedFixtures.setUp();
    FinishedFixtures.download(FinishedFixtures.BOOK, 45);
    var delegate = new DeleteHarness();
    delegate.onStartSync();
    delegate.progressWorker.respond(200, PodcastFixtures.remote(8100, 200, true));
    Test.assertMessage(delegate.pending != null, "next batch waits");
    delegate.onStopSync();
    Test.assertEqual(FinishedFixtures.deletes(), 1);
    Test.assertMessage(!Downloads.inBookIndex(FinishedFixtures.BOOK), "never playable half gone");
    delegate = FinishedFixtures.sync();
    Test.assertMessage(BookStore.get(FinishedFixtures.BOOK) == null, "finished by the next sync");
    Test.assertEqual(FinishedFixtures.deletes(), 0);
    FinishedFixtures.clear();
    return true;
}

(:test)
function finishedBooksSettingsShowInTheMenus(logger) {
    FinishedFixtures.clear();
    FinishedFixtures.download(FinishedFixtures.BOOK, 1);
    var menu = new DownloadedMenu();
    var row = menu.getItem(menu.findItemById("removefinished"));
    var off = row.getSubLabel();
    Test.assertEqual(new BookActionMenu(FinishedFixtures.BOOK, "").findItemById("keepbook"), -1);
    new DownloadedMenuDelegate(menu).onSelect(row);
    Test.assertMessage(FinishedBooks.enabled(), "switched on");
    Test.assertMessage(!row.getSubLabel().equals(off), "and shown");

    var book = new BookActionMenu(FinishedFixtures.BOOK, "");
    var keep = book.getItem(book.findItemById("keepbook"));
    new BookActionMenuDelegate(FinishedFixtures.BOOK).onSelect(keep);
    Test.assertMessage(FinishedBooks.isKept(FinishedFixtures.BOOK), "kept");
    new BookActionMenuDelegate(FinishedFixtures.BOOK).onSelect(keep);
    Test.assertMessage(!FinishedBooks.isKept(FinishedFixtures.BOOK), "released");
    FinishedFixtures.clear();
    return true;
}
